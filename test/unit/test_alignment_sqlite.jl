using Test
using PormG
using Logging
using Dates
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# Mock SQLite Settings
struct MockSQLite <: PormG.PormGSQLite end
# ORDER BY renders NULL placement via a library-version probe (#75); pin a modern version on the
# mock so order_by works without a live driver (same pattern as test_order_by_nulls.jl).
PormG.backend_sqlite_version(::MockSQLite) = 3045000
# Use a dummy path and key to prevent cross-test contamination in runtests.jl
MockSettings = PormG.Configuration.Settings(
    connections=MockSQLite(),
    change_data=true,
    db_def_folder="mock_sl_path"
)
PormG.config["mock_sl_key"] = MockSettings

# Manually include and initialize models instead of @import_models mapping
include("../integration/db_sl/models.jl")
import .models as M
PormG.Models.set_models(M, "mock_sl_path")
import PormG.QueryBuilder: Q, Qor, F, Exists, OuterRef, Subquery, Count, Concat, inspect_query, Case, When, Sum, Avg, Value, Round, _with
# #618: `Max` gives a CharField-typed projection alias, the shape a pattern lookup can actually reach
# (`_having_alias_formatter` resolves `format_text_sql` for MAX over a text column, so the value
# guard passes). `OperObject`/`SQLField` build the unknown-operator case, which has no fluent spelling.
import PormG.QueryBuilder: Max, OperObject, SQLField

# Error messages carry ANSI colour when `Base.have_color` is true and are stripped by `_emsg` when it
# is not. A local run is non-TTY so the codes are gone; CI runs with colour ON. Any `occursin` whose
# needle SPANS a colorized token therefore passes locally and fails on CI. Match plain text instead.
_plain(msg::AbstractString) = replace(msg, r"\e\[[0-9;]*m" => "")

@testset "SQLite Parameter Alignment Verification (Real Models)" begin
    # 1. Positional Cross-Check with Real Schema
    q = M.Result.objects
    # Using lowercase as PormG internal fields are lowercased
    q.filter("driverid__nationality" => "Brazilian", "positionorder" => 1)

    insp = q |> inspect_query

    buckets = insp[:parameter_buckets]

    @test "Brazilian" in buckets[:where]
    @test 1 in buckets[:where]
    @test buckets[:where] == ["Brazilian", 1]

    sql = insp[:sql_text]
    @test match(r"WHERE.*$"s, sql) !== nothing && count(==('?'), sql) == 2
end

@testset "Alignment Verification - Join Overrides (Real Models)" begin
    # Using cjoin (custom join) to inject parameters directly into ON clause
    q = M.Result.objects.filter("positionorder" => 1) # This goes to :where

    q.cjoin("raceid" => "Race", filters=["year" => 2000], warn=false)

    # Trigger the join by accessing a field from the related model
    q.values("raceid__name", "points")

    insp = q |> inspect_query

    # Parameters order for SQLite: CTE, SELECT, UPDATE, JOIN, WHERE, HAVING
    # 2000 (from cjoin) is in :join bucket
    # 1 (from filter) is in :where bucket

    ins_buckets = insp[:parameter_buckets]
    @test 2000 in ins_buckets[:join]
    @test 1 in ins_buckets[:where]

    @test insp[:parameters] == [2000, 1]
end

@testset "Alignment Verification - cjoin Rejects Base-Model Filters" begin
    q = M.Result.objects

    @test_throws PormGError begin
        q.cjoin("raceid" => "Race", filters=["points" => 10], warn=false)
    end
end


@testset "Alignment Verification - Recursive Subquery (Real Models)" begin
    # Subqueries must inherit parent's context but restore it afterwards
    inner_q = M.Circuit.objects.filter("country" => "Italy").values("circuitid")
    middle_q = M.Race.objects.filter("circuitid__@in" => inner_q, "year" => 1991).values("raceid")
    outer_q = M.Result.objects.filter("raceid__@in" => middle_q, "positionorder" => 1)

    insp = outer_q |> inspect_query

    # All these parameters land in the :where bucket of the main query
    # because subqueries in filters are processed while context is :where.
    # Order should be depth-first expansion: Italy, 1991, 1
    @test insp[:parameters] == ["Italy", 1991, 1]
end

# ─────────────────────────────────────────────────────────────────────────────
# Correlated EXISTS: OuterRef("pk") should bind to the parent query alias, not
# to a parameter, while ordinary child filters still land in the WHERE bucket.
# The child query projection is deliberately ignored so EXISTS always renders
# SELECT 1 with LIMIT 1.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - Correlated Exists resolves OuterRef pk" begin
    child_query = M.Just_a_test_deletion.objects
    child_query.values("id")
    child_query.filter(
        "test_result" => OuterRef("pk"),
        "name__@icontains" => "roll"
    )

    q = M.Result.objects
    q.filter("positionorder" => 1, Exists(child_query))
    q.values("resultid")

    insp = q |> inspect_query
    sql = insp[:sql_text]

    @test contains(sql, "EXISTS (SELECT 1")
    @test contains(sql, "FROM \"just_a_test_deletion\" as \"R1\"")
    @test contains(sql, "\"R1\".\"test_result\" = \"Tb\".\"resultid\"")
    @test contains(sql, "pormg_lower(\"R1\".\"name\") LIKE pormg_lower(?)")
    @test contains(sql, "LIMIT 1)")
    @test !contains(sql, "\"R1\".\"id\" as id")

    @test insp[:parameter_buckets][:where] == [1, "%roll%"]
    @test insp[:parameters] == [1, "%roll%"]
end

# ─────────────────────────────────────────────────────────────────────────────
# Correlated EXISTS with Qor: multiple Exists predicates should render as an OR
# group while sharing the parent alias and keeping child parameters in SQL-text
# order inside the WHERE bucket.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - Qor combines correlated Exists predicates" begin
    fast_lap_query = M.Lap_times.objects.filter(
        "raceid" => OuterRef("raceid"),
        "driverid" => OuterRef("driverid"),
        "milliseconds__@lte" => 90000,
    )

    pit_stop_query = M.Pit_stops.objects.filter(
        "raceid" => OuterRef("raceid"),
        "driverid" => OuterRef("driverid"),
        "milliseconds__@lte" => 30000,
    )

    q = M.Result.objects.filter(Qor(Exists(fast_lap_query), Exists(pit_stop_query)))

    insp = q |> inspect_query
    sql = insp[:sql_text]

    @test length(collect(eachmatch(r"EXISTS \(SELECT 1", sql))) == 2
    @test contains(sql, " OR ")
    # The OR group must be wrapped in parens so it ANDs correctly with other outer filters
    @test contains(sql, "WHERE (EXISTS")
    @test contains(sql, "\"R1\".\"raceid\" = \"Tb\".\"raceid\"")
    @test contains(sql, "\"R1\".\"driverid\" = \"Tb\".\"driverid\"")
    @test contains(sql, "\"R2\".\"raceid\" = \"Tb\".\"raceid\"")
    @test contains(sql, "\"R2\".\"driverid\" = \"Tb\".\"driverid\"")

    @test insp[:parameter_buckets][:where] == [90000, 30000]
    @test insp[:parameters] == [90000, 30000]
end

# ─────────────────────────────────────────────────────────────────────────────
# OuterRef guardrail: a top-level query has no parent alias to resolve against.
# This keeps accidental OuterRef usage from becoming a silent self-comparison or
# a bound parameter with the wrong semantics.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - OuterRef requires correlated context" begin
    q = M.Result.objects.filter("raceid" => OuterRef("raceid"))

    @test_throws PormGError begin
        q |> inspect_query
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# EXISTS context restoration: a child query that builds joins temporarily enters
# join context. After Exists returns, later parent filters must still land in the
# outer WHERE bucket, preserving SQLite positional parameter alignment.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - Exists restores parent parameter context" begin
    child_query = M.Just_a_test_deletion.objects.filter(
        "test_result" => OuterRef("pk"),
        "test_result__statusid__status" => "Finished",
    )

    q = M.Result.objects.filter(Exists(child_query), "points__@gte" => 5)

    insp = q |> inspect_query

    @test contains(insp[:sql_text], "EXISTS (SELECT 1")
    @test contains(insp[:sql_text], "JOIN \"result\"")
    # Scalar filter after EXISTS must be AND-connected in the WHERE clause,
    # not merged into the subquery. This is the Django-compatible pattern:
    # WHERE EXISTS (... LIMIT 1) AND "Tb"."points" >= ?
    @test contains(insp[:sql_text], "LIMIT 1) AND")
    @test isempty(insp[:parameter_buckets][:join])
    @test insp[:parameter_buckets][:where] == ["Finished", 5]
    @test insp[:parameters] == ["Finished", 5]
end

@testset "Alignment Verification - Multi-Join Stress (Real Models)" begin
    # Multiple filter conditions across different joined tables all go to :where bucket
    # Even though satisfying them requires INNERJOINs, the parameters appear in WHERE clause
    q = M.Result.objects.filter(
        "driverid__surname" => "Senna",      # Requires join, but param in WHERE
        "constructorid__name" => "McLaren",  # Requires join, but param in WHERE
        "raceid__year" => 1988,              # Requires join, but param in WHERE
        "points" => 10                       # Direct Result field in WHERE
    )

    insp = q |> inspect_query

    # Verify bucket structure
    # All WHERE-clause parameters (regardless of join requirement) go to :where bucket
    join_params = insp[:parameter_buckets][:join]
    where_params = insp[:parameter_buckets][:where]

    @test length(join_params) == 0  # No custom join conditions
    @test length(where_params) == 4 # All 4 parameters in WHERE

    # Verify specific values in WHERE bucket
    @test "Senna" in where_params
    @test "McLaren" in where_params
    @test 1988 in where_params
    @test 10 in where_params

    # Verify final parameter order matches WHERE clause (since CTE, SELECT, UPDATE, JOIN are empty)
    final_params = insp[:parameters]
    @test final_params == ["Senna", "McLaren", 1988, 10]

    # Verify SQL has exactly 4 positional markers all in WHERE clause
    @test count(==('?'), insp[:sql_text]) == 4

    # Verify INNER JOINs were generated (required to resolve joined fields)
    @test contains(insp[:sql_text], "INNER JOIN")
end


@testset "Alignment Verification - Real-world CTE" begin
    # CTE filters for races in 1991 (lands in :cte)
    # Main query filters for winners (lands in :where)

    races_91 = M.Race.objects.filter("year" => 1991).values("raceid")

    q = M.Result.objects.filter("positionorder" => 1)

    # Add CTE
    _with(q, "r91", races_91, join_field="raceid" => "raceid")

    insp = q |> inspect_query

    # Verify Buckets
    buckets = insp[:parameter_buckets]
    @test 1991 in buckets[:cte]
    @test 1 in buckets[:where]

    # Verify Order
    @test insp[:parameters] == [1991, 1]

    # Verify SQL placeholder count
    @test count(==('?'), insp[:sql_text]) == 2

    # Execution Test (removed for unit testing)
end

@testset "Alignment Verification - Operator Variations (Comparisons)" begin
    # Test @gt, @gte, @lt, @lte operators
    q = M.Result.objects.filter(
        "points__@gt" => 5,    # Greater than
        "points__@lte" => 20   # Less than or equal
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test 5 in where_params
    @test 20 in where_params
    @test length(where_params) == 2

    @test count(==('?'), insp[:sql_text]) == 2
end

@testset "Alignment Verification - Operator Variations (Membership)" begin
    # Test @in and @nin operators
    q = M.Result.objects.filter(
        "positionorder__@in" => [1, 2, 3]
    )

    insp = q |> inspect_query

    # Each element of the array becomes a parameter
    where_params = insp[:parameter_buckets][:where]
    @test 1 in where_params
    @test 2 in where_params
    @test 3 in where_params
end

@testset "Alignment Verification - Operator Variations (Range)" begin
    # Test @range operator for BETWEEN
    q = M.Result.objects.filter(
        "points__@range" => [5, 15]
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test 5 in where_params
    @test 15 in where_params
    @test length(where_params) == 2
end

@testset "Alignment Verification - Operator Variations (NULL checks)" begin
    # Test @isnull operator
    q = M.Result.objects.filter(
        "fastestlaptime__@isnull" => true
    )

    insp = q |> inspect_query

    # @isnull typically doesn't add parameters, SQL generates IS NULL
    # This test ensures it doesn't break parameter alignment
    total_params = length(insp[:parameters])
    @test total_params == 0 || (total_params == 1 && insp[:parameters][1] == true)
end

@testset "Alignment Verification - Multiple CTEs" begin
    # Test 2 CTEs to verify DETERMINISTIC ordering (critical for positional params)
    brazilian_drivers = M.Driver.objects.filter("nationality" => "Brazilian").values("driverid")
    winning_races = M.Race.objects.filter("year" => 1991).values("raceid")

    q = M.Result.objects
    _with(q, "br_drivers", brazilian_drivers, join_field="driverid" => "driverid")
    _with(q, "races_91", winning_races, join_field="raceid" => "raceid")
    q.filter("positionorder" => 1)

    insp = q |> inspect_query

    cte_params = insp[:parameter_buckets][:cte]
    where_params = insp[:parameter_buckets][:where]

    # Both CTE parameters should be in :cte bucket
    @test "Brazilian" in cte_params
    @test 1991 in cte_params
    @test 1 in where_params

    # For SQLite positional params, order is CRITICAL: CTE must come before WHERE
    final_params = insp[:parameters]
    @test length(final_params) == 3
    @test final_params[3] == 1  # WHERE param (positionorder=1) must be last
    # Both CTE params in first 2 positions (order preserved from insertion)
    @test final_params[1] == "Brazilian"
    @test final_params[2] == 1991
end

# ─────────────────────────────────────────────────────────────────────────────
# CTE emission order: declaration order, not name-hash order
# The WITH clause is emitted by iterating `q.ctes`. While that was a plain `Dict`,
# the emitted order came from hashing the CTE NAME STRINGS, so renaming a CTE
# reordered the SQL — and so did upgrading Julia, since 1.13.0 changed string
# hashing and flipped the pair used by the testset above. Text and parameters
# always flipped together, so binding stayed correct; what was lost was that one
# query rendered one SQL string. This pins declaration order for a pair chosen at
# runtime *because* a plain Dict would iterate it backwards on this Julia, so the
# test cannot pass vacuously on a future version whose hashing changes again.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - CTE order follows declaration, not name hash" begin
    # Find a name pair that a plain Dict iterates AGAINST insertion order on this
    # Julia. This is the positive control: it is the pair that used to render
    # backwards, and it is recomputed per version rather than hard-coded.
    # Deliberately synthetic names: a CTE called "results" or "races" would also match
    # the real table name elsewhere in the SQL, and the position checks below would be
    # reading the FROM clause instead of the WITH clause.
    candidates = ["zcte_" * string(c1, c2) for c1 in 'a':'f' for c2 in 'a':'f']
    inverting = nothing
    for a in candidates, b in candidates
        a == b && continue
        probe = Dict{String,Int}()
        probe[a] = 1
        probe[b] = 2
        if collect(keys(probe)) != [a, b]
            inverting = (a, b)
            break
        end
    end
    # Anti-vacuity: if no such pair exists, this testset proves nothing and must fail
    # rather than report a green that means "Dict happened to behave today".
    @test inverting !== nothing

    name_a, name_b = inverting

    # Same two-CTE shape as the testset above: the first CTE binds "Brazilian",
    # the second binds 1991, and the trailing WHERE binds 1.
    function render(first_name, second_name)
        brazilian = M.Driver.objects.filter("nationality" => "Brazilian").values("driverid")
        races91 = M.Race.objects.filter("year" => 1991).values("raceid")
        q = M.Result.objects
        _with(q, first_name, brazilian, join_field="driverid" => "driverid")
        _with(q, second_name, races91, join_field="raceid" => "raceid")
        q.filter("positionorder" => 1)
        return inspect_query(q)
    end

    insp = render(name_a, name_b)
    sql = insp[:sql_text]

    # The CTE declared first must appear first in the WITH clause...
    @test first(findfirst(name_a, sql)) < first(findfirst(name_b, sql))
    # ...and its parameter must therefore bind first.
    @test insp[:parameters] == ["Brazilian", 1991, 1]

    # Declaring the SAME two names in the OPPOSITE order must reverse the TEXT. This is
    # what separates "ordered by declaration" from "ordered by something stable but
    # unrelated" — sorting the names would produce the same order for both calls here.
    rev = render(name_b, name_a)
    rev_sql = rev[:sql_text]
    @test first(findfirst(name_b, rev_sql)) < first(findfirst(name_a, rev_sql))
    # The parameter vector is UNCHANGED, and that is the correct expectation, not a
    # weaker one: "Brazilian" belongs to whichever CTE was declared first, so a vector
    # that tracks declaration order looks identical in both calls. It is the pairing of
    # this with the reversed text above that shows text and parameters moved together.
    @test rev[:parameters] == ["Brazilian", 1991, 1]
end

@testset "Alignment Verification - Complex Nested Join Paths" begin
    # Test deep traversal: Result -> Race -> Circuit with filters at multiple levels
    q = M.Result.objects.filter(
        "raceid__circuitid__country" => "Italy",  # 2-level join
        "raceid__year" => 1990,                     # 1-level join
        "points" => 15                              # Direct field
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test "Italy" in where_params
    @test 1990 in where_params
    @test 15 in where_params
    @test length(where_params) == 3

    # Verify joins were created
    @test contains(insp[:sql_text], "JOIN")
end

@testset "Alignment Verification - Mixed Operators in Single Query" begin
    # Combine multiple operator types in one query
    q = M.Result.objects.filter(
        "points__@gt" => 0,                    # Greater than
        "positionorder__@in" => [1, 2],        # In list (2 params)
        "grid__@range" => [5, 20],             # Range (2 params)
        "fastestlap__@isnull" => false         # NULL check (0 or 1 params)
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]

    # Verify key parameters are present
    @test 0 in where_params
    @test 1 in where_params
    @test 2 in where_params
    @test 5 in where_params
    @test 20 in where_params

    # Verify parameter count matches markers
    param_count = length(insp[:parameters])
    marker_count = count(==('?'), insp[:sql_text])
    @test param_count == marker_count
end

@testset "Alignment Verification - Parameter Count Total Validation" begin
    # Comprehensive validation that all buckets sum to total parameters
    q = M.Result.objects.filter(
        "driverid__nationality" => "British",
        "raceid__year" => 1992,
        "points__@gte" => 10
    )

    insp = q |> inspect_query

    buckets = insp[:parameter_buckets]
    total_in_buckets = sum(length(v) for v in values(buckets))
    total_in_params = length(insp[:parameters])

    @test total_in_buckets == total_in_params
    @test total_in_params == 3
end

@testset "Alignment Verification - DISTINCT with Parameters" begin
    # Test that DISTINCT queries correctly bucket parameters
    q = M.Result.objects.filter("raceid__year" => 1994).distinct()

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test 1994 in where_params

    # Verify DISTINCT is in SQL
    @test contains(insp[:sql_text], "DISTINCT")
end

@testset "Alignment Verification - Field-to-Field Comparison (F Expressions)" begin
    # Test F() expressions for field-to-field comparisons
    # This is an advanced feature; verify it doesn't break alignment
    q = M.Result.objects

    # Note: F() in filters might not be supported depending on implementation
    # This test documents the expected behavior when it is supported
    insp = q |> inspect_query

    # Basic check that query builds without F expressions crashing
    @test insp[:dialect] == :sqlite
    @test insp[:operation] == :select
end

@testset "Alignment Verification - Custom Join with Multiple Conditions" begin
    # Test cjoin with multiple conditions in ON clause
    q = M.Result.objects.filter("raceid__year" => 2000)

    # Apply custom join to Result -> Race with 2 conditions
    q.cjoin("raceid" => "Race", filters=["raceid__year" => 2000, "raceid__round" => 1], warn=false)
    q.values("raceid__name")

    insp = q |> inspect_query

    join_params = insp[:parameter_buckets][:join]

    # Both cjoin conditions should be in :join bucket
    @test 2000 in join_params
    @test 1 in join_params
end

@testset "Alignment Verification - Parameter Bucket Isolation" begin
    # Verify that parameters land in exactly ONE bucket (no cross-bucket contamination)
    # even if the same literal appears in different contexts
    races_91 = M.Race.objects.filter("year" => 1991).values("raceid")

    q = M.Result.objects.filter("positionorder" => 1)
    _with(q, "r91", races_91, join_field="raceid" => "raceid")

    insp = q |> inspect_query

    buckets = insp[:parameter_buckets]
    cte_params = buckets[:cte]
    where_params = buckets[:where]

    # Verify non-empty buckets
    @test 1991 in cte_params
    @test 1 in where_params
    @test length(cte_params) == 1
    @test length(where_params) == 1

    # Verify order in final params matches bucket order: CTE first, WHERE second
    final_params = insp[:parameters]
    @test final_params == [1991, 1]
end

@testset "Alignment Verification - Empty Results Don't Break Alignment" begin
    # Test that queries returning no results still maintain correct alignment
    q = M.Result.objects.filter(
        "driverid__surname" => "Nonexistent_Driver_12345",
        "points" => 999
    )

    insp = q |> inspect_query

    # Parameters should still be bucketed correctly even if no rows match
    where_params = insp[:parameter_buckets][:where]
    @test "Nonexistent_Driver_12345" in where_params
    @test 999 in where_params
    @test count(==('?'), insp[:sql_text]) == 2
end

@testset "Alignment Verification - Negative Operators (@ne)" begin
    # Test @ne (not equal) operator
    q = M.Result.objects.filter(
        "driverid__surname__@ne" => "Hamilton"
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test "Hamilton" in where_params
    @test contains(insp[:sql_text], "<>") || contains(insp[:sql_text], "!=")
end

@testset "Alignment Verification - Negative Operators (@nin)" begin
    # Test @nin (not in) operator
    q = M.Result.objects.filter(
        "positionorder__@nin" => [1, 2, 3]
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test 1 in where_params
    @test 2 in where_params
    @test 3 in where_params
    @test contains(insp[:sql_text], "NOT IN")
end

@testset "Alignment Verification - LIMIT with Parameter" begin
    # #46: LIMIT binds under its own `:limit` bucket, which flattens after `:where`.
    q = M.Result.objects.filter("points" => 10).limit(5)

    insp = q |> inspect_query

    @test insp[:parameter_buckets][:where] == [10]
    @test insp[:parameter_buckets][:limit] == [5]
    @test insp[:parameters] == [10, 5]
    @test contains(insp[:sql_text], "LIMIT ?")
    @test count(==('?'), insp[:sql_text]) == 2
end

@testset "Alignment Verification - OFFSET with Parameter" begin
    # #46: an offset with no limit. SQLite has no standalone OFFSET, so the renderer supplies its
    # no-limit spelling, `LIMIT -1` — a constant, not a bound value.
    q = M.Result.objects.filter("points__@gt" => 5).offset(10)

    insp = q |> inspect_query

    @test insp[:parameter_buckets][:where] == [5]
    @test insp[:parameter_buckets][:limit] == [10]
    @test insp[:parameters] == [5, 10]
    @test contains(insp[:sql_text], "LIMIT -1 \nOFFSET ?")
    @test count(==('?'), insp[:sql_text]) == 2
end

@testset "Alignment Verification - UPDATE Parameter Alignment" begin
    # Test that UPDATE operations bucket parameters correctly
    # UPDATE params go to :update bucket, WHERE params to :where bucket
    q = M.Result.objects.filter("raceid__year" => 1990)

    # Perform an UPDATE with show_query=:inspection to run the builder but SKIP execution
    insp = q.update("points" => 25, show_query=:inspection)

    # Check that UPDATE bucket was populated correctly
    @test insp[:operation] == :update
    @test 25 in insp[:parameter_buckets][:update]
    @test 1990 in insp[:parameter_buckets][:where]

    # Post-assignment parameters order for SQL (SET before WHERE). The filter crosses a join, so since
    # #765 it binds twice: once in the `pk IN (…)` selection, once in the EXISTS fence — text order.
    @test insp[:parameters] == [25, 1990, 1990]
    @test count(==('?'), insp[:sql_text]) == length(insp[:parameters])

    # Also verify a SELECT query never touches :update bucket
    q_select = M.Result.objects.filter("raceid__year" => 1990)
    insp_select = q_select |> inspect_query

    @test 1990 in insp_select[:parameter_buckets][:where]
    @test length(insp_select[:parameter_buckets][:update]) == 0  # SELECT has no UPDATE params
end

@testset "Alignment Verification - DELETE Inspection" begin
    # Test that DELETE operations bucket parameters correctly for positional logic
    q = M.Result.objects.filter("resultid" => 999)

    # Preferred mutation inspection pattern: show_query=:dict
    insp_raw = q.delete(show_query=:dict)

    # Result has dependents to cascade to, so the filter renders in the key read that comes first
    # (#1342, #1370), and the root's DELETE is scoped by the keys it returns: on this mock pool there
    # are none, so `WHERE (1 = 0)` with nothing bound.
    @test insp_raw isa Vector
    insp = insp_raw[1]
    @test insp[:operation] == :select && insp[:model] == "result"
    @test insp[:dialect] == :sqlite
    @test insp[:bucketing] == :positional

    # Parameters should go into the :where bucket
    @test 999 in insp[:parameter_buckets][:where]
    @test insp[:parameters] == [999]

    # Verify SQL shape
    @test startswith(insp[:sql_text], "SELECT \"Tb\".\"resultid\" FROM \"result\" AS \"Tb\" WHERE")
    @test count(==('?'), insp[:sql_text]) == 1

    root = insp_raw[end]
    @test root[:operation] == :delete && root[:model] == "result"
    @test root[:sql_text] == "DELETE FROM \"result\" AS \"Tb\" WHERE (1 = 0)"
    @test isempty(root[:parameters])
end

@testset "Alignment Verification - F() Expression in Filter" begin
    # Test F() (field reference) for field-to-field comparisons in filters
    # F expressions inject column references (no parameters) alongside scalar params
    # Example: "points" > grid (compare field to field, not field to literal)
    q = M.Result.objects.filter("points__@gt" => F("grid"))

    insp = q |> inspect_query

    # F() expressions should NOT add parameters
    # Only the right-hand side (grid column) is referenced
    where_params = insp[:parameter_buckets][:where]

    # No scalar parameters from the F() expression
    @test length(where_params) == 0 || !any(p -> p == "grid", where_params)

    # Verify SQL references the grid column
    sql = insp[:sql_text]
    @test contains(sql, ">")
    @test contains(sql, "grid")
end

# ─────────────────────────────────────────────────────────────────────────────
# Bitwise Alignment: SQLite Bitwise AND, OR, NOT, Shifts, and XOR Emulation
# Verifies that SQLite bitwise operations are aligned positionally with ? placeholders,
# and specifically verifies SQLite XOR emulated parameter duplication for:
#   1. Scalar RHS: F("points") ⊻ 4
#   2. Nested parameterized expression: (F("points") & 7) ⊻ 4
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - SQLite Bitwise Operations & XOR Duplication" begin
    # Test values(), filter(), and update() contexts
    
    # 1. values() with AND
    q_val = M.Result.objects.values("res" => F("points") & 4)
    insp_val = q_val |> inspect_query
    @test contains(insp_val[:sql_text], "&")
    @test insp_val[:parameters] == [4]
    
    # 2. filter() with AND
    q_filt = M.Result.objects.filter((F("points") & 4) > 0)
    insp_filt = q_filt |> inspect_query
    @test contains(insp_filt[:sql_text], "&")
    @test insp_filt[:parameters] == [4, 0]
    
    # 3. update() with OR
    q_upd = M.Result.objects.filter("resultid" => 1)
    insp_upd = q_upd.update("points" => F("points") | 2, show_query=:inspection)
    @test contains(insp_upd[:sql_text], "|")
    @test insp_upd[:parameter_buckets][:update] == [2]

    # 3b. values() with scalar-left shifts must keep the literal parameterized.
    q_shift_left = M.Result.objects.values("res" => 1 << F("points"))
    insp_shift_left = q_shift_left |> inspect_query
    @test contains(insp_shift_left[:sql_text], "<<")
    @test count(==('?'), insp_shift_left[:sql_text]) == 1
    @test insp_shift_left[:parameters] == [1]

    q_shift_right = M.Result.objects.values("res" => 8 >> F("points"))
    insp_shift_right = q_shift_right |> inspect_query
    @test contains(insp_shift_right[:sql_text], ">>")
    @test count(==('?'), insp_shift_right[:sql_text]) == 1
    @test insp_shift_right[:parameters] == [8]
    
    # 4. XOR Emulation with Scalar RHS: F("points") ⊻ 4
    # Emulated SQL: ((points | 4) - (points & 4))
    # Positional parameters: [4, 4]
    q_xor = M.Result.objects.values("res" => F("points") ⊻ 4)
    insp_xor = q_xor |> inspect_query
    sql_xor = insp_xor[:sql_text]
    @test contains(sql_xor, "|") && contains(sql_xor, "&") && contains(sql_xor, "-")
    @test count(==('?'), sql_xor) == 2
    @test insp_xor[:parameters] == [4, 4]
    
    # 5. XOR Emulation with Nested Expression: (F("points") & 7) ⊻ 4
    # Emulated SQL: (((points & 7) | 4) - ((points & 7) & 4))
    # Positional parameters: [7, 4, 7, 4]
    q_nested = M.Result.objects.values("res" => (F("points") & 7) ⊻ 4)
    insp_nested = q_nested |> inspect_query
    sql_nested = insp_nested[:sql_text]
    @test count(==('?'), sql_nested) == 4
    @test insp_nested[:parameters] == [7, 4, 7, 4]
end


@testset "Alignment Verification - Wildcard/LIKE Operators" begin
    # Test @contains (LIKE) operator
    q = M.Result.objects.filter("raceid__name__@contains" => "Grand Prix")

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    # LIKE parameters are typically wrapped with wildcards
    @test any(contains(string(p), "Grand Prix") for p in where_params)
    @test contains(insp[:sql_text], "LIKE")
end

@testset "Alignment Verification - Case-Insensitive LIKE" begin
    # Test @icontains operator
    q = M.Result.objects.filter("raceid__name__@icontains" => "grand prix")

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test length(where_params) >= 1

    # Verify LIKE is present (case insensitivity implemented)
    @test contains(insp[:sql_text], "LIKE") || contains(insp[:sql_text], "COLLATE")
end

@testset "Alignment Verification - Multiple Filters on Same Field" begin
    # Test multiple conditions on the same field
    q = M.Result.objects.filter(
        "points__@gte" => 5,
        "points__@lte" => 15
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test 5 in where_params
    @test 15 in where_params
    @test length(where_params) == 2

    # Both should be in WHERE clause
    @test count(==('?'), insp[:sql_text]) == 2
end

@testset "Alignment Verification - String Startswith (@startswith)" begin
    # Test @startswith operator
    q = M.Result.objects.filter("driverid__surname__@startswith" => "Hami")

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test length(where_params) >= 1
    @test contains(insp[:sql_text], "LIKE")
end

@testset "Alignment Verification - String Endswith (@endswith)" begin
    # Test @endswith operator
    q = M.Result.objects.filter("driverid__surname__@endswith" => "ton")

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test length(where_params) >= 1
    @test contains(insp[:sql_text], "LIKE")
end

# ─────────────────────────────────────────────────────────────────────────────
# Case-insensitive prefix/suffix lookups on SQLite (#604)
# @istartswith / @iendswith fold through the pormg_lower UDF (#78) exactly as @icontains does, so
# they must wrap BOTH sides and still carry the ESCAPE clause — the value is escaped first and the
# wildcard appended after, and `\` has no case, so folding leaves the escape intact. Asserting
# pormg_lower alone would pass on a renderer that had dropped the escape, so ESCAPE is checked too.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - Case-Insensitive Prefix/Suffix SQLite (#604)" begin
    # istartswith → pormg_lower(col) LIKE pormg_lower(?) with 'val%'
    insp_isw = M.Result.objects.filter("driverid__surname__@istartswith" => "ham") |> inspect_query
    @test contains(insp_isw[:sql_text], "pormg_lower")
    @test contains(insp_isw[:sql_text], "LIKE")
    @test contains(insp_isw[:sql_text], "ESCAPE")
    @test !contains(insp_isw[:sql_text], "NOT LIKE")
    @test "ham%" in insp_isw[:parameter_buckets][:where]

    # iendswith → pormg_lower(col) LIKE pormg_lower(?) with '%val'
    insp_iew = M.Result.objects.filter("driverid__surname__@iendswith" => "TON") |> inspect_query
    @test contains(insp_iew[:sql_text], "pormg_lower")
    @test contains(insp_iew[:sql_text], "ESCAPE")
    @test !contains(insp_iew[:sql_text], "NOT LIKE")
    @test "%TON" in insp_iew[:parameter_buckets][:where]

    # nistartswith → pormg_lower(col) NOT LIKE pormg_lower(?) with 'val%'
    insp_nisw = M.Result.objects.filter("driverid__surname__@nistartswith" => "ham") |> inspect_query
    @test contains(insp_nisw[:sql_text], "pormg_lower")
    @test contains(insp_nisw[:sql_text], "NOT LIKE")
    @test contains(insp_nisw[:sql_text], "ESCAPE")
    @test "ham%" in insp_nisw[:parameter_buckets][:where]

    # niendswith → pormg_lower(col) NOT LIKE pormg_lower(?) with '%val'
    insp_niew = M.Result.objects.filter("driverid__surname__@niendswith" => "TON") |> inspect_query
    @test contains(insp_niew[:sql_text], "pormg_lower")
    @test contains(insp_niew[:sql_text], "NOT LIKE")
    @test contains(insp_niew[:sql_text], "ESCAPE")
    @test "%TON" in insp_niew[:parameter_buckets][:where]

    # A `%` in the VALUE is escaped, not treated as a wildcard — the escape survives folding because
    # the backslash is case-less. This is the assertion that would have caught the silent form of
    # #604, where an unwired operator skipped decoration AND escaping together.
    insp_esc = M.Result.objects.filter("driverid__surname__@istartswith" => "a%b") |> inspect_query
    @test "a\\%b%" in insp_esc[:parameter_buckets][:where]
end

# ─────────────────────────────────────────────────────────────────────────────
# Case-insensitive equality on SQLite (#634)
# @iexact / @niexact fold both sides through pormg_lower (#78) and compare with `=` / `<>`. They are
# verbatim lookups, so unlike the LIKE family above there is no ESCAPE clause and a `%` in the value
# binds as a literal character — asserting the parameter unchanged is what separates this from an
# `ILIKE`-without-wildcards implementation, which would have matched `a%b` against `aXYZb`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - Case-Insensitive Equality SQLite (#634)" begin
    insp_ie = M.Result.objects.filter("driverid__surname__@iexact" => "a%b") |> inspect_query
    @test contains(insp_ie[:sql_text], "WHERE pormg_lower(\"Tb_1\".\"surname\") = pormg_lower(?)\n")
    @test !contains(insp_ie[:sql_text], "LIKE")
    @test !contains(insp_ie[:sql_text], "ESCAPE")
    @test "a%b" in insp_ie[:parameter_buckets][:where]

    insp_nie = M.Result.objects.filter("driverid__surname__@niexact" => "a%b") |> inspect_query
    @test contains(insp_nie[:sql_text], "WHERE pormg_lower(\"Tb_1\".\"surname\") <> pormg_lower(?)\n")
    @test !contains(insp_nie[:sql_text], "ESCAPE")
    @test "a%b" in insp_nie[:parameter_buckets][:where]
end

@testset "Alignment Verification - Prefix/Suffix Operators (@lt, @lte, @gt, @gte combined)" begin
    # Test all comparison operators together on different fields
    q = M.Result.objects.filter(
        "points__@gte" => 0,
        "grid__@lt" => 20,
        "laps__@lte" => 200,
        "positionorder__@gt" => 0
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test 0 in where_params
    @test 20 in where_params
    @test 200 in where_params
    @test length(where_params) >= 4
end

@testset "Alignment Verification - Three-Level Join Path with Filters" begin
    # Test deep nested path: Result -> Race -> Circuit -> (future) with filters at each level
    q = M.Result.objects.filter(
        "raceid__year" => 2010,           # Result -> Race
        "raceid__circuitid__country" => "Monaco"  # Result -> Race -> Circuit
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test 2010 in where_params
    @test "Monaco" in where_params

    # Both JOINs should be generated
    join_count = count("JOIN", insp[:sql_text])
    @test join_count >= 2
end

@testset "Alignment Verification - OR Logic (Qor)" begin
    # Test OR conditions using Qor
    q = M.Result.objects.filter(
        Qor(
            "driverid__surname" => "Senna",
            "driverid__surname" => "Prost"
        )
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test "Senna" in where_params
    @test "Prost" in where_params

    # Verify OR appears in SQL
    @test contains(insp[:sql_text], "OR")
end

@testset "Alignment Verification - CTE with JOIN Back" begin
    # CTE + custom join: Verify parameters bucket correctly
    races_91 = M.Race.objects.filter("year" => 1991).values("raceid")

    q = M.Result.objects
    _with(q, "races_1991", races_91, join_field="raceid" => "raceid")

    q.cjoin("driverid" => "Driver", filters=["nationality" => "Brazilian"], warn=false)
    q.filter("points" => 10)
    q.values("raceid__name", "driverid__surname", "points")

    insp = q |> inspect_query

    cte_params = insp[:parameter_buckets][:cte]
    join_params = insp[:parameter_buckets][:join]
    where_params = insp[:parameter_buckets][:where]

    @test 1991 in cte_params
    @test "Brazilian" in join_params
    @test 10 in where_params

    # Verify concatenation order
    final_params = insp[:parameters]
    @test final_params[1] == 1991
    @test "Brazilian" in final_params[2:end]
    @test final_params[end] == 10
end

@testset "Alignment Verification - Multiple CTEs with Cross-Join" begin
    # Test 2+ CTEs that need to be referenced
    cte1 = M.Driver.objects.filter("nationality" => "British").values("driverid")
    cte2 = M.Constructor.objects.filter("nationality" => "British").values("constructorid")

    q = M.Result.objects
    _with(q, "uk_drivers", cte1, join_field="driverid" => "driverid")
    _with(q, "uk_constructors", cte2, join_field="constructorid" => "constructorid")

    insp = q |> inspect_query

    cte_params = insp[:parameter_buckets][:cte]
    # Both "British" strings should be in CTE bucket
    british_count = count(p -> p == "British", cte_params)
    @test british_count == 2
end

@testset "Alignment Verification - Chained Filters (Sequential Calls)" begin
    # Test building query through multiple sequential filter calls
    q = M.Result.objects
    q.filter("raceid__year" => 1999)
    q.filter("points__@gt" => 0)
    q.filter("driverid__nationality" => "German")

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test 1999 in where_params
    @test 0 in where_params
    @test "German" in where_params
    @test length(where_params) == 3
end

@testset "Alignment Verification - Empty Filter (No Parameters)" begin
    # Verify alignment doesn't break with no filters
    q = M.Result.objects
    q.values("driverid", "points")

    insp = q |> inspect_query

    # No parameters in any bucket
    total_params = length(insp[:parameters])
    @test total_params == 0

    # No parameter markers in SQL
    @test count(==('?'), insp[:sql_text]) == 0
end

@testset "Alignment Verification - Exclusion Operators Full Coverage" begin
    # Test all NOT variants: @ne, @nin, @notcontains, etc.
    q = M.Result.objects.filter(
        "positionorder__@ne" => 1,
        "points__@nin" => [0, 1]
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    @test 1 in where_params
    @test 0 in where_params

    # Verify NOT logic is present
    @test contains(insp[:sql_text], "NOT") || contains(insp[:sql_text], "<>")
end

@testset "Alignment Verification - Negated Pattern/Range Operators SQLite (#207)" begin
    # Exercise the SQLite render path for the #207 negated twins (test_operators.jl
    # gates the PostgreSQL shapes via a PG mock). "NOT LIKE" contains "LIKE" and
    # "NOT BETWEEN" contains "BETWEEN", so each assertion checks the "NOT " prefix.

    # ncontains → NOT LIKE '%val%'
    insp_nc = M.Result.objects.filter("driverid__surname__@ncontains" => "Sen") |> inspect_query
    @test contains(insp_nc[:sql_text], "NOT LIKE")
    @test "%Sen%" in insp_nc[:parameter_buckets][:where]

    # nicontains → pormg_lower(col) NOT LIKE pormg_lower(?)  (Unicode case-fold UDF, #78)
    insp_nic = M.Result.objects.filter("driverid__surname__@nicontains" => "sen") |> inspect_query
    @test contains(insp_nic[:sql_text], "pormg_lower")
    @test contains(insp_nic[:sql_text], "NOT LIKE")
    @test "%sen%" in insp_nic[:parameter_buckets][:where]

    # nstartswith → NOT LIKE 'val%'
    insp_nsw = M.Result.objects.filter("driverid__surname__@nstartswith" => "Ham") |> inspect_query
    @test contains(insp_nsw[:sql_text], "NOT LIKE")
    @test "Ham%" in insp_nsw[:parameter_buckets][:where]

    # nendswith → NOT LIKE '%val'
    insp_new = M.Result.objects.filter("driverid__surname__@nendswith" => "ton") |> inspect_query
    @test contains(insp_new[:sql_text], "NOT LIKE")
    @test "%ton" in insp_new[:parameter_buckets][:where]

    # nrange → NOT BETWEEN ? AND ?  (positional params preserved in order)
    insp_nr = M.Result.objects.filter("positionorder__@nrange" => [1, 3]) |> inspect_query
    @test contains(insp_nr[:sql_text], "NOT BETWEEN")
    @test insp_nr[:parameter_buckets][:where] == [1, 3]

    # niunaccent_* are PostgreSQL-only — the SQLite renderer must throw *its* PostgreSQL-required
    # error, NOT the AbstractType "value must be a String" fallback (which would signal a
    # mis-dispatch). Assert the cause so a wrong-error regression can't masquerade as a pass.
    for (path, val) in [("driverid__surname__@niunaccent_contains", "sen"),
                        ("driverid__surname__@niunaccent_exact", "senna")]
      err_pg = try
        M.Result.objects.filter(path => val) |> inspect_query
        nothing
      catch e
        e
      end
      @test err_pg !== nothing
      @test occursin("which SQLite does not support (supported on PostgreSQL)", sprint(showerror, err_pg))   # #1129: the capability table's wording
    end
end

@testset "Alignment Verification - Boolean Field Filters" begin
    # Test filtering on an explicit BooleanField
    # Passing true/false to BooleanField demonstrates the parameterisation layer's 
    # handling of boolean literals without type errors (Bool parameters are tracked properly).
    q = M.New_join_position.objects.filter("boolean_field" => true, "result__@gt" => 5)

    insp = q |> inspect_query

    # Verify query builds correctly and parameters are captured
    @test length(insp[:parameters]) == 2

    # Check presence of true/false in the :where bucket
    # PormG stores the original parameter values before execution casting
    @test true in insp[:parameter_buckets][:where]
    @test 5 in insp[:parameter_buckets][:where]

    # Verify operator
    @test contains(insp[:sql_text], "=")
end

@testset "Alignment Verification - Parameter Type Consistency" begin
    # Verify that parameters maintain type information through inspection
    q = M.Result.objects.filter(
        "points" => 15,           # Integer
        "raceid__year" => 2005,   # Integer
        "driverid__nationality" => "Italian"  # String
    )

    insp = q |> inspect_query

    params = insp[:parameters]

    # Verify types are preserved
    @test any(p isa Integer for p in params)
    @test any(p isa String for p in params)
end

@testset "Alignment Verification - Large Parameter Sets" begin
    # Test with many parameters to ensure alignment doesn't degrade
    large_array = collect(1:100)

    q = M.Result.objects.filter(
        "positionorder__@in" => large_array
    )

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]

    # All 100 values should be in WHERE bucket
    @test length(where_params) == 100
    @test length(insp[:parameters]) == 100

    # All values accounted for
    @test all(i in where_params for i in large_array)
end

@testset "Alignment Verification - Bucket Count Consistency" begin
    # Meta-test: Verify that for every query, 
    # sum(bucket_sizes) == total_parameters
    q1 = M.Result.objects.filter("points" => 5)
    q2 = M.Result.objects.filter("raceid__year" => 2000, "points__@gt" => 10)
    q3 = M.Result.objects

    for q in [q1, q2, q3]
        insp = q |> inspect_query
        buckets = insp[:parameter_buckets]

        total_in_buckets = sum(length(v) for v in values(buckets))
        total_params = length(insp[:parameters])

        @test total_in_buckets == total_params
    end
end

@testset "Alignment Verification - Where/Having Bucket Distinction" begin
    # Document expected behavior: WHERE vs HAVING (when implemented)
    # For now, most aggregates go to WHERE until aggregation is in filters
    q = M.Result.objects.filter("points" => 10)

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]
    having_params = insp[:parameter_buckets][:having]

    # Since we're filtering on a direct field, goes to WHERE
    @test 10 in where_params
    @test length(having_params) == 0
end

@testset "Alignment Verification - Mixing Logic in Custom Join (Q/Qor)" begin
    # Test recursive normalization of Q and Qor filters inside cjoin
    q = M.Result.objects

    # Passing Q and Qor with plain fields that should be prefixed
    q.cjoin("driverid" => "Driver", filters=[
        Q("nationality" => "Brazilian", Qor("forename" => "Ayrton", "forename" => "Nelson"))
    ], warn=false)

    q.filter("points" => 10)
    q.values("driverid__surname")

    insp = q |> inspect_query
    sql = insp[:sql_text]

    # 10 is in :where
    # Brazilian, Ayrton, Nelson should ideally land in :join
    join_params = insp[:parameter_buckets][:join]
    where_params = insp[:parameter_buckets][:where]

    @test "Brazilian" in join_params
    @test "Ayrton" in join_params
    @test "Nelson" in join_params
    @test 10 in where_params

    # Verify the SQL ON clause contains the join predicates (not WHERE)
    @test contains(sql, "JOIN")
    # Regex: ensure 'nationality' appears between ON and WHERE, not in WHERE clause
    @test match(r"ON\s+.*?nationality.*?WHERE"s, sql) !== nothing
    # Regex: ensure 'forename' appears between ON and WHERE, not in WHERE clause
    @test match(r"ON\s+.*?forename.*?WHERE"s, sql) !== nothing
end

@testset "Alignment Verification - set_context! Stability (Join Context)" begin
    # Verify that build_row_join_sql_text sets :join context properly
    q = M.Result.objects
    q.cjoin("driverid" => "Driver", filters=["nationality" => "German"], warn=false)
    q.filter("points" => 5)
    q.values("driverid__surname")

    insp = q |> inspect_query
    sql = insp[:sql_text]

    # "German" must be in :join, 5 in :where
    @test insp[:parameter_buckets][:join] == ["German"]
    @test insp[:parameter_buckets][:where] == [5]

    # Verify "German" is in ON clause, not WHERE clause
    @test match(r"ON\s+.*?nationality.*?WHERE"s, sql) !== nothing
end

@testset "Alignment Verification - cjoin FK Target Validation" begin
    # Verify that cjoin validates ForeignKey target model match
    # Result.driverid is a FK pointing to Driver
    # Calling cjoin with a mismatched target should raise an error

    q = M.Result.objects

    # This should raise an error because driverid points to Driver, not Constructor
    @test_throws PormGError begin
        q.cjoin("driverid" => "Constructor", filters=["name" => "Ferrari"])
    end

    # This should succeed because we use the correct target (Driver)
    q2 = M.Result.objects
    q2.cjoin("driverid" => "Driver", filters=["nationality" => "Italian"], warn=false)
    q2.values("driverid__surname")

    insp = q2 |> inspect_query
    # Verify filter was added to join context
    @test "Italian" in insp[:parameter_buckets][:join]
end

@testset "Alignment Verification - cjoin Auto-Discovery Warning (Default=true)" begin
    # Test that cjoin emits a warning when auto-discovering join target PK (default behavior)
    # This catches accidental joins to wrong models
    q = M.Result.objects

    # Capture warning: cjoin on non-FK field "positionorder" should warn
    warn_buffer = IOBuffer()

    with_logger(ConsoleLogger(warn_buffer, Logging.Warn)) do
        q.cjoin("positionorder" => "Result", warn=true)  # Explicit warn=true
        q.values("positionorder__points")
    end

    # Verify warning was logged
    warn_text = String(take!(warn_buffer))
    @test contains(warn_text, "auto-discovered") || contains(warn_text, "cjoin")
end

@testset "Alignment Verification - cjoin Auto-Discovery Warning (Suppressed)" begin
    # Test that warn=false suppresses the auto-discovery warning
    q = M.Result.objects

    # Suppress warning explicitly
    warn_buffer = IOBuffer()

    warn_count_before = length(String(take!(warn_buffer)))

    with_logger(ConsoleLogger(warn_buffer, Logging.Warn)) do
        q.cjoin("positionorder" => "Result", warn=false)  # Suppress warning
        q.values("positionorder__points")
    end

    warn_text = String(take!(warn_buffer))
    warn_count_after = length(warn_text)

    # With warn=false, the specific auto-discovery warning should not appear
    # (other warnings may still exist, but not this one)
    @test !contains(warn_text, "auto-discovered join target primary key")
end

@testset "Alignment Verification - cjoin Placeholder Integrity (Mixed CTE+JOIN+WHERE)" begin
    # Comprehensive test: verify that SQL placeholder count matches parameter vector length
    # when mixing CTEs, JOINs, and WHERE filters
    races_91 = M.Race.objects.filter("year" => 1991).values("raceid")

    q = M.Result.objects
    _with(q, "r91", races_91, join_field="raceid" => "raceid")
    q.cjoin("driverid" => "Driver", filters=["nationality" => "Brazilian"], warn=false)
    q.filter("points" => 10)
    q.values("driverid__surname")

    insp = q |> inspect_query
    sql = insp[:sql_text]
    params = insp[:parameters]

    # CRITICAL: Count of '?' in SQL must match length of parameters
    placeholder_count = count(==('?'), sql)
    param_count = length(params)

    @test placeholder_count == param_count
    @test placeholder_count == 3  # 1991 (CTE) + Brazilian (JOIN) + 10 (WHERE)

    # Verify buckets sum to total
    cte_len = length(insp[:parameter_buckets][:cte])
    join_len = length(insp[:parameter_buckets][:join])
    where_len = length(insp[:parameter_buckets][:where])

    @test cte_len + join_len + where_len == param_count
end

@testset "Alignment Verification - on() merges filters and overrides join type" begin
    # on() should behave like a dedicated ON-clause API for an existing join path.
    # Multiple calls against the same path should merge predicates, while join_type
    # should override the join keyword used by the SQL builder.
    q = M.Result.objects
    q.on("driverid", "nationality" => "Brazilian")
    q.on("driverid", "code" => "SEN", join_type="INNER")
    q.filter("points" => 10)
    q.values("driverid__surname")

    insp = q |> inspect_query
    sql = insp[:sql_text]

    @test insp[:parameter_buckets][:join] == ["Brazilian", "SEN"]
    @test insp[:parameter_buckets][:where] == [10]
    @test contains(sql, "INNER JOIN")
    @test match(r"ON\s+.*?nationality.*?code.*?WHERE"s, sql) !== nothing
end

@testset "Alignment Verification - on() supports reverse joins" begin
    # Reverse joins are the main reason a dedicated ON API exists.
    # The base rows should be preserved while only matching reverse rows attach.
    q = M.Result.objects
    q.on("test_deletion", "name" => "reverse-join-a")
    q.filter("resultid__@in" => [1, 2, 3])
    q.values("resultid", "test_deletion__name")

    insp = q |> inspect_query
    sql = insp[:sql_text]

    @test insp[:parameter_buckets][:join] == ["reverse-join-a"]
    @test insp[:parameter_buckets][:where] == [1, 2, 3]
    @test contains(sql, "LEFT JOIN")
    # PormG uses table aliases in ON clauses (e.g. "Tb_1"."name"), so the table name
    # "just_a_test_deletion" appears in the JOIN clause (before ON), not inside the ON condition.
    # The correct check: table name appears in the JOIN clause, field name appears in the ON clause.
    @test match(r"JOIN.*?test_deletion.*?ON.*?name.*?WHERE"s, sql) !== nothing
end

@testset "Alignment Verification - Positive HAVING" begin
    # Test that parameters in HAVING (aggregate filters) land in :having bucket
    # Note: Aggregate filters must refer to an alias from values() that uses an aggregate function
    q = M.Result.objects.values("raceid__circuitid__name", "total_points" => Sum("points"))
    q.filter("total_points__@gt" => 1000)

    insp = q |> inspect_query

    having_params = insp[:parameter_buckets][:having]
    @test 1000 in having_params
    @test length(having_params) == 1

    # Verify SQL contains HAVING and points
    @test contains(insp[:sql_text], "HAVING")
    @test contains(insp[:sql_text], "SUM")
end

@testset "Alignment Verification - DELETE Inspection" begin
    # Test DELETE operation parameters land in :where bucket.
    # Use a leaf model (no inbound FKs) so delete() returns a single dict.
    # Models with inbound FKs (e.g. Result) produce a multi-step cascade plan.
    q = M.New_join_position.objects.filter("id" => 5)

    insp = q.delete(show_query=:dict)

    @test insp[:operation] == :delete
    @test 5 in insp[:parameter_buckets][:where]
    @test contains(insp[:sql_text], "DELETE")
end

@testset "Alignment Verification - DELETE Cascade Inspection" begin
    # Deleting a model with inbound FKs produces a multi-step cascade plan.
    # Each step is a Dict with :operation, :sql_text, :parameter_buckets, etc.
    # Result has inbound FKs from Just_a_test_deletion (CASCADE, SET_NULL, SET_DEFAULT)
    # and Just_a_nested_roll_back (CASCADE through Just_a_test_deletion).
    q = M.Result.objects.filter("resultid" => 5)

    insp = q.delete(show_query=:dict)

    # Cascade produces a Vector of steps (SET_DEFAULT, SET_NULL, nested DELETE, DELETE, root DELETE)
    @test insp isa Vector
    @test length(insp) >= 2   # at minimum: dependent handling + root delete

    # The last step must be the root DELETE on the target model
    root_step = insp[end]
    @test root_step[:operation] == :delete
    @test contains(root_step[:sql_text], "DELETE")
    @test contains(lowercase(root_step[:model]), "result")

    # Every step must carry valid metadata. The first reads the root's keys (#1342, #1370), and every
    # later step is scoped by them.
    @test insp[1][:operation] == :select
    for step in insp
        @test haskey(step, :operation)
        @test haskey(step, :sql_text)
        @test step[:operation] in (:select, :delete, :update)

        # #452: every step binds exactly one value per rendered marker.
        #
        # This is the F1 fixture, and it reaches the multi-path shape for real: Just_a_test_deletion
        # declares TWO CASCADE foreign keys to Result (test_result / test_result2), so the collector
        # holds two entries for it and for Just_a_nested_roll_back below it. Before the fix those two
        # steps rendered 2 markers against 4 bound values each — the plan the F1 models actually
        # produce, not a synthetic one. It never fired against a live database only because nothing
        # populates test_result2, so the `_exists` probe pruned the second path.
        #
        # Counted inline rather than through helper_marker_alignment.jl: this file predates that
        # helper and does not include it, and the helper's own header says not to retrofit the
        # hand-written counts already here.
        #
        # Since #1370 only the key read binds a value on this mock: the root's filter renders there,
        # and every later step is scoped by the keys, which a mock reads none of (`(1 = 0)`). So the
        # count below is 0 == 0 after the key read, and the two-path shape is pinned by its text.
        @test count(==('?'), step[:sql_text]) == length(step[:parameters])
    end
    @test insp[1][:parameters] == [5]
    # Two top-level arms, one per foreign key to Result, on the multi-path statement: a dropped or
    # doubled path changes the count (`(?:WHERE|OR) ("Tb"."<fk>" IN`).
    # One statement for that model: a path emitted as a second statement would hide behind the arm
    # count of the first.
    @test count(s -> s[:model] == "just_a_test_deletion" && s[:operation] == :delete, insp) == 1
    jatd = insp[findfirst(s -> s[:model] == "just_a_test_deletion" && s[:operation] == :delete, insp)]
    arms = [m.captures[1] for m in eachmatch(r"(?:WHERE|OR) \(\"Tb\"\.\"(\w+)\" IN", jatd[:sql_text])]
    @test Set(arms) == Set(["test_result", "test_result2"]) && length(arms) == 2
end

@testset "Alignment Verification - INSERT Inspection" begin
    # Test INSERT operation parameters land in :select bucket (as expected from execution_write.jl)

    # Use .create(...) which is the primary user-facing terminal method
    # We pass show_query=:inspection to avoid DB persistence
    # The Result model requires these non-null fields
    insp = M.Result.objects.create(
        "raceid" => 1,
        "driverid" => 1,
        "constructorid" => 1,
        "statusid" => 1,
        "grid" => 18,
        "positiontext" => "1",
        "positionorder" => 1,
        "points" => 25,
        "laps" => 50,
        show_query=:inspection
    )

    @test insp[:operation] == :insert
    @test 25 in insp[:parameter_buckets][:select]
    @test 50 in insp[:parameter_buckets][:select]
    @test 18 in insp[:parameter_buckets][:select]

    @test contains(insp[:sql_text], "INSERT INTO")
end

@testset "Alignment Verification - INSERT column order follows call order (#97)" begin
    # The test above only checks parameter *membership* in the :select bucket, which
    # passes for any permutation. #97 is specifically about determinism: because
    # q.insert is now an OrderedDict, the emitted column list must follow the *call*
    # order on the positional (SQLite `?`) backend too, not hash order. This is the
    # property that lets create() be golden-tested as an exact string.
    #
    # Columns and their bound values are pushed in lockstep (execution_write.jl), so once
    # the column order is pinned the params are pinned with it. We assert the column
    # order directly, which is what a plain Dict would scramble.
    call_order = ["statusid", "laps", "raceid", "points",
                  "driverid", "positionorder", "constructorid", "positiontext", "grid"]

    insp = M.Result.objects.create(
        "statusid"      => 91,
        "laps"          => 92,
        "raceid"        => 93,
        "points"        => 94,
        "driverid"      => 95,
        "positionorder" => 96,
        "constructorid" => 97,
        "positiontext"  => "98",
        "grid"          => 99,
        show_query=:inspection
    )

    sql = insp[:sql_text]
    # Column list is the first parenthesised group: INSERT INTO "results" ( ... ) VALUES ...
    lo = findfirst('(', sql)
    hi = findnext(')', sql, lo)
    colsec = sql[lo:hi]
    col_order = [m.captures[1] for m in eachmatch(r"\"([^\"]+)\"", colsec)]

    # Deterministic and equal to the call order — the exact behavior a plain Dict breaks.
    @test col_order == call_order
    # One positional marker per column, and no extras.
    @test count(==('?'), sql) == length(call_order)
end

@testset "Alignment Verification - UPDATE with JOIN Alignment" begin
    # Test UPDATE with JOIN: parameters should be ordered: :update -> :join -> :where
    # Scenario: Update Result points to 25 for drivers from Brazil in 1990
    q = M.Result.objects.filter("raceid__year" => 1990)

    # Add a custom join with a filter (lands in :join bucket)
    q.cjoin("driverid" => "Driver", filters=["nationality" => "Brazilian"], join_type="INNER", warn=false)   # stated, since no filter reads it (#2079)

    # Run UPDATE inspection
    insp = q.update("points" => 25, show_query=:inspection)

    buckets = insp[:parameter_buckets]
    @test 25 in buckets[:update]
    @test "Brazilian" in buckets[:join]
    @test 1990 in buckets[:where]

    # Verify concatenation order for positional params: Update, then Join, then Where — and since
    # #765 that Join/Where pair twice, as the text prints it: the `pk IN (…)` selection, then the
    # EXISTS fence (a second build, lifted as one clause-ordered run).
    @test insp[:parameters] == [25, "Brazilian", 1990, "Brazilian", 1990]
    @test count(==('?'), insp[:sql_text]) == length(insp[:parameters])
end

@testset "Alignment Verification - Saturation Test (All Query Buckets)" begin
    # Logic: Construct a complex query combining CTE, Custom Joins, WHERE, and HAVING contexts simultaneously.
    # Why: This acts as a saturation test to ensure PormGSQLiteParam correctly concatenates 
    # vcat(cte, select, update, join, where, having) in precision alignment matching the generated SQL string.

    races_91 = M.Race.objects.filter("year" => 1991).values("raceid")

    q = M.Result.objects

    # 1. Provide CTE parameter (should go to :cte)
    _with(q, "r91", races_91, join_field="raceid" => "raceid")

    # 2. Provide JOIN parameter (should go to :join)
    q.cjoin("driverid" => "Driver", filters=["nationality" => "Brazilian"], warn=false)

    # 3. Provide WHERE parameter (should go to :where)
    q.filter("points__@gt" => 5)

    # 4. Provide HAVING parameter (should go to :having)
    q.values("driverid__surname", "total_points" => Sum("points"))
    q.filter("total_points__@gt" => 100)

    insp = q |> inspect_query

    buckets = insp[:parameter_buckets]

    @test 1991 in buckets[:cte]
    @test "Brazilian" in buckets[:join]
    @test 5 in buckets[:where]
    @test 100 in buckets[:having]

    # Verify final positional array matches string order exactly: CTE -> (SELECT) -> (UPDATE) -> JOIN -> WHERE -> HAVING
    @test insp[:parameters] == [1991, "Brazilian", 5, 100]

    # Verify exact marker count matches parameter array length
    @test count(==('?'), insp[:sql_text]) == 4

    # Test that each keyword exists in the actual query output
    @test contains(uppercase(insp[:sql_text]), "WITH")
    @test contains(uppercase(insp[:sql_text]), "JOIN")
    @test contains(uppercase(insp[:sql_text]), "WHERE")
    @test contains(uppercase(insp[:sql_text]), "HAVING")
end

@testset "Saturation Test - Full Pipeline Stress" begin
    # Logic: Populate EVERY bucket with MULTIPLE parameters (CTE, JOIN, WHERE, HAVING).
    # Why: This verifies that concatenation order is strict and deterministic across all possible query sections.

    # 1. CTE Elements (Order: races_91 then drivers_br)
    # Making races_91 CTE complex: its internal query exercises SELECT (Case/When),
    # JOIN (cjoin), WHERE (filter), and HAVING (aggregate alias filter).
    #
    # IMPORTANT DISCOVERY: CTE-internal params do NOT all land in :cte bucket.
    # CTE-internal JOIN/HAVING params leak into the parent's :join/:having buckets
    # because set_context! inside the CTE builder overrides the parent's :cte context.
    # Only CTE SELECT and WHERE params remain in the :cte bucket.
    races_91 = M.Race.objects
    # CTE-internal SELECT: only the condition value is parameterized (round > ?),
    # `then=2` and `default=3` are rendered as SQL literals (THEN 2, ELSE 3).
    races_91.values("raceid", "points_avg" => Avg("round"), "cat" => Case([When("round__@gt" => 1, then=2)], default=3))
    # CTE-internal JOIN: param "Monza". #432 — its `?` renders inside the WITH, between the CTE's
    # SELECT list and its WHERE, so it belongs in :cte at that position. It used to leak into the
    # PARENT's :join bucket, which flattens after :select, putting it four values too late.
    races_91.cjoin("circuitid" => "Circuit", filters=["name" => "Monza"], warn=false)
    # CTE-internal WHERE: param 1991 → :cte bucket
    races_91.filter("year" => 1991)
    # CTE-internal HAVING: param 5. Same story as "Monza" — it used to leak to the parent's :having,
    # which flattens LAST, so it landed at the very end of the statement's values.
    races_91.filter("points_avg__@gt" => 5)

    drivers_br = M.Driver.objects.filter("nationality" => "Brazilian").values("driverid")

    q = M.Result.objects
    _with(q, "r91", races_91, join_field="raceid" => "raceid")
    _with(q, "drivers_br", drivers_br, join_field="driverid" => "driverid")

    # 2. Outer JOIN Elements (Order: Italian -> VET -> MSC)
    q.cjoin("driverid" => "Driver", filters=[
        "nationality" => "Italian",
        "code__@in" => ["VET", "MSC"]
    ], warn=false)

    # 3. Outer WHERE Elements (Order: 10 -> 20 -> 5 -> 5)
    q.filter(
        "points__@gte" => 10,
        "points__@lte" => 20,
        "grid__@gt" => 5,
        "positionorder__@lt" => 5
    )

    # 4. Outer SELECT Elements (Order: 20, 10) and HAVING Elements (Order: 8)
    q.values(
        "driverid__surname",
        "avg_points" => Avg("points"),
        "custom_cat" => Case([
                When("points__@gt" => 20, then=3),
                When("points__@gt" => 10, then=2)
            ], default=1)
    )
    q.filter("avg_points__@gt" => 8)

    insp = q |> inspect_query

    # STRICT ORDER VERIFICATION:
    # vcat(cte, select, update, join, where, having)
    #
    # #432 CORRECTED THIS EXPECTATION. The previous vector asserted the misbind as if it were the
    # design: a CTE body's JOIN and HAVING values leaked into the PARENT's :join and :having
    # buckets, so "Monza" flattened after the outer SELECT's five CASE values and the CTE's
    # HAVING(5) flattened dead last — while both of their `?` markers render inside the leading
    # WITH. The order below is derived from PostgreSQL's `$N` positions, which are authoritative
    # for text order, and SQLite now matches it exactly (modulo `@in`, which PostgreSQL binds as one
    # array parameter and SQLite expands to two `?` — a dialect split, not a misalignment).
    #
    # Bucket distribution:
    #   :cte    = [1, 2, 3, "Monza", 1991, 5, "Brazilian"]
    #             races_91's WHOLE body in text order — SELECT CASE(cond=1, then=2, default=3),
    #             JOIN ON("Monza"), WHERE(1991), HAVING(5) — then drivers_br's WHERE.
    #   :select = [20, 3, 10, 2, 1]             — outer CASE WHEN (condition, then, condition, then, default)
    #   :join   = ["Italian", "VET", "MSC"]     — outer cjoin only
    #   :where  = [10, 20, 5, 5]                — outer WHERE filters
    #   :having = [8]                            — outer HAVING only
    #
    # Within each CASE/WHEN, parameter order follows SQL text:
    #   WHEN condition THEN then_val ... ELSE else_val END
    expected_order = [
        1, 2, 3, "Monza", 1991, 5,             # CTE r91, in text order: SELECT CASE, JOIN ON, WHERE, HAVING
        "Brazilian",                            # CTE drivers_br WHERE
        20, 3, 10, 2, 1,                       # Outer SELECT: When(>20, then=3), When(>10, then=2), default=1
        "Italian", "VET", "MSC",                # Outer JOIN
        10, 20, 5, 5,                           # Outer WHERE (points range, grid, positionorder)
        8                                       # Outer HAVING
    ]

    @test insp[:parameters] == expected_order
    @test count(==('?'), insp[:sql_text]) == length(expected_order)
end

@testset "Alignment Verification - LIMIT/OFFSET bind as parameters (#46)" begin
    # Until #46 LIMIT and OFFSET were printed into the SQL as integer literals — safe, since the
    # setters only take an Integer, but the statement text then differed per page size. They now
    # bind like every other user value: LIMIT first, then OFFSET, after everything else.
    q = M.Driver.objects.filter("nationality" => "British")
    q.limit(10).offset(5)

    insp = q |> inspect_query

    @test insp[:parameters] == ["British", 10, 5]
    @test insp[:parameter_buckets][:limit] == [10, 5]
    @test count(==('?'), insp[:sql_text]) == 3
    @test contains(insp[:sql_text], "LIMIT ? \nOFFSET ?")
    @test !occursin(r"LIMIT \d|OFFSET \d", insp[:sql_text])
end

@testset "Alignment Verification - deepcopy Isolation Test" begin
    # Verify that deepcopying a query builder completely isolates its parameter buckets.
    # This guarantees that mutating a copied query (e.g., in bulk execution)
    # doesn't illegally append parameters to the original query's buckets.

    q1 = M.Result.objects.filter("points" => 10)
    q2 = deepcopy(q1)

    # Mutate the copy
    q2.filter("points" => 99)

    insp1 = q1 |> inspect_query
    insp2 = q2 |> inspect_query

    # Original query should remain untouched
    @test insp1[:parameters] == [10]
    @test insp1[:parameter_buckets][:where] == [10]

    # Copied query should have both parameters
    @test insp2[:parameters] == [10, 99]
    @test insp2[:parameter_buckets][:where] == [10, 99]
end

@testset "Alignment Verification - Context Restoration (Subqueries)" begin
    # Verify that after building a subquery (which uses its own temporary contextual 
    # buckets or shares them), the parent query's original bucket context is restored.
    # This prevents parameters added *after* the subquery from leaking into the wrong bucket.

    inner = M.Circuit.objects.filter("country" => "Italy").values("circuitid")
    q = M.Result.objects.filter("raceid__circuitid__@in" => inner)

    # This parameter is added AFTER the subquery is processed.
    # It must correctly land in the parent's :where bucket.
    q.filter("positionorder" => 1)

    insp = q |> inspect_query

    # Both "Italy" (from subquery) and 1 (from parent) should be in the :where bucket
    # due to depth-first resolution of the filter tree.
    @test insp[:parameters] == ["Italy", 1]
    @test insp[:parameter_buckets][:where] == ["Italy", 1]
end

@testset "Alignment Verification - SELECT-phase Bucket Test" begin
    # Verify that parameters introduced in the SELECT clause (via values())
    # correctly land in the :select bucket. This typically happens with CASE/WHEN.

    q = M.Result.objects.filter("points__@gte" => 10)

    # This Case/When expression is in the SELECT clause, so all its parameters
    # (condition 1, then 100, default 0) must land in the :select bucket.
    q.values("resultid", "bonus" => Case([When("positionorder" => 1, then=100)], default=0))

    insp = q |> inspect_query

    # Order:
    # :select bucket -> [1, 100, 0] (from Case When: condition, then, default)
    # :where bucket  -> [10] (from filter points >= 10)
    @test insp[:parameters] == [1, 100, 0, 10]
    @test insp[:parameter_buckets][:select] == [1, 100, 0]
    @test insp[:parameter_buckets][:where] == [10]
end

@testset "Alignment Verification - Default Equality Operator" begin
    # Many operators are tested with explicit `@` suffixes (@lt, @in), but the 
    # default equality path (no suffix) is implicitly the most common.
    # This explicit test documents the expected behavior for future readers.

    q = M.Driver.objects.filter("nationality" => "British")

    insp = q |> inspect_query

    @test insp[:parameters] == ["British"]
    @test insp[:parameter_buckets][:where] == ["British"]

    # Verify the SQL uses '=' and not some other operator mapping
    # SQLite dialect rendering for equality is '='
    @test contains(insp[:sql_text], "=")
    @test !contains(insp[:sql_text], "<>")
end

@testset "Alignment Verification - Value(x) Parameterization" begin
    # Value(x) should push its argument to `add_parameter!` instead of rendering as a raw SQL literal.
    # This prevents SQL injection if user input is ever passed to Value().

    # String value — must be parameterized, not rendered as '...'
    q = M.Result.objects.values("resultid", "label" => Value("hello"))
    insp = q |> inspect_query
    @test insp[:parameters] == ["hello"]
    @test insp[:parameter_buckets][:select] == ["hello"]
    @test !contains(insp[:sql_text], "'hello'")   # must NOT be literal
    @test contains(insp[:sql_text], "?")            # must be placeholder

    # Number value — must be parameterized, not rendered as raw number
    q2 = M.Result.objects.values("resultid", "score" => Value(42))
    insp2 = q2 |> inspect_query
    @test insp2[:parameters] == [42]
    @test insp2[:parameter_buckets][:select] == [42]

    # Nothing value — must stay as NULL literal (can't parameterize NULL)
    q3 = M.Result.objects.values("resultid", "empty" => Value(nothing))
    insp3 = q3 |> inspect_query
    @test isempty(insp3[:parameters])
    @test contains(insp3[:sql_text], "NULL")
end

@testset "Alignment Verification - Round(precision) Parameterization" begin
    # Round(col, precision) should parameterize the precision argument
    # instead of interpolating it as a raw integer literal. Over a float: over an
    # integer the places add nothing and bind nothing (#1196), asserted below.

    q = M.Result.objects.values("resultid", "rounded_pts" => Round("points", 2))
    insp = q |> inspect_query

    # Precision should be parameterized in the :select bucket
    @test 2 in insp[:parameters]
    @test 2 in insp[:parameter_buckets][:select]
    @test contains(insp[:sql_text], "ROUND")
    @test contains(insp[:sql_text], "?")

    # #1196: over an integer `Round` is that integer, so no precision is bound at all.
    qi = M.Result.objects.values("resultid", "rounded_grid" => Round("grid", 2))
    inspi = qi |> inspect_query
    @test isempty(inspi[:parameters])
    @test isempty(inspi[:parameter_buckets][:select])
end

@testset "Saturation Test - Recursive Subquery Ordering" begin
    # Subqueries in WHERE clause should follow depth-first parameter injection 
    # while correctly restoring the parent's bucket context.

    inner = M.Circuit.objects.filter("country" => "Italy").values("circuitid")
    middle = M.Race.objects.filter("circuitid__@in" => inner, "year__@gte" => 1990).values("raceid")

    q = M.Result.objects.filter("raceid__@in" => middle, "points__@gte" => 18)
    q.filter("constructorid__nationality" => "British") # Append another where param

    insp = q |> inspect_query

    # Expected ordering in WHERE bucket: Italy -> 1990 -> 18 -> British
    @test insp[:parameters] == ["Italy", 1990, 18, "British"]
    @test count(==('?'), insp[:sql_text]) == 4
end

@testset "Alignment Verification - Context Restoration After Subquery" begin
    # Logic: After a subquery is expanded in a filter, the parent's :where context
    # must be restored so that subsequent filter parameters still land in :where.
    # Why: execution.jl saves/restores `old_context` (lines 166-182) when building
    # subqueries. If the restore is broken, the second filter parameter would be
    # silently routed to whatever bucket the subquery left active.

    inner = M.Circuit.objects.filter("country" => "Italy").values("circuitid")

    q = M.Result.objects
    # First filter contains a subquery — its params ("Italy") expand depth-first in :where
    q.filter("raceid__circuitid__@in" => inner)
    # Second filter is added AFTER subquery — must still go to :where, not a stale context
    q.filter("positionorder" => 1)

    insp = q |> inspect_query

    where_params = insp[:parameter_buckets][:where]

    # Both parameters must be in :where in depth-first order: "Italy" then 1
    @test where_params == ["Italy", 1]

    # Final parameter order: subquery param first, then parent's param
    @test insp[:parameters] == ["Italy", 1]

    # Placeholder count must match
    @test count(==('?'), insp[:sql_text]) == 2
end

@testset "Alignment Verification - Context Restoration With CTE + Subquery" begin
    # Logic: Combine CTE (params in :cte) with a subquery in WHERE plus a post-subquery filter.
    # Why: Ensures context restoration works when multiple bucket types are active in the same query.

    # CTE: races in 1991 (param goes to :cte)
    races_91 = M.Race.objects.filter("year" => 1991).values("raceid")

    q = M.Result.objects
    _with(q, "r91", races_91, join_field="raceid" => "raceid")

    # Subquery in WHERE filter
    italian_circuits = M.Circuit.objects.filter("country" => "Italy").values("circuitid")
    q.filter("raceid__circuitid__@in" => italian_circuits)

    # Post-subquery filter — must go to :where, not :cte or any stale context
    q.filter("positionorder" => 1)

    insp = q |> inspect_query

    cte_params = insp[:parameter_buckets][:cte]
    where_params = insp[:parameter_buckets][:where]

    # 1991 must be in :cte; "Italy" and 1 must be in :where in depth-first order
    @test cte_params == [1991]
    @test where_params == ["Italy", 1]

    # Final order: CTE first, then WHERE (depth-first: Italy, then 1)
    @test insp[:parameters] == [1991, "Italy", 1]
    @test count(==('?'), insp[:sql_text]) == 3
end


# ═══════════════════════════════════════════════════════════════════════════════
# SECTION: related_objects Coverage Tests
# Tests exercising the `related_objects` dictionary on ModelType, which powers
# reverse-join resolution in build_joins.jl.
# ═══════════════════════════════════════════════════════════════════════════════

@testset "Related Objects - Second related_name (test_deletion2)" begin
    # Just_a_test_deletion has two FKs to Result:
    #   test_result  → related_name="test_deletion"
    #   test_result2 → related_name="test_deletion2"
    # This test verifies the second related_name resolves correctly.
    q = M.Result.objects
    q.values("resultid", "test_deletion2__name")
    q.filter("test_deletion2__name" => "some-value")

    insp = q |> inspect_query
    sql = insp[:sql_text]

    # The reverse relation must produce a JOIN
    @test contains(sql, "JOIN")
    # The just_a_test_deletion table must appear in the JOIN clause
    @test match(r"JOIN.*?just_a_test_deletion.*?ON"s, sql) !== nothing
    # Filter value lands in :where bucket
    @test insp[:parameter_buckets][:where] == ["some-value"]
end

@testset "Related Objects - Chained reverse join (Result → test_deletion → nested)" begin
    # Chain: Result ← Just_a_test_deletion (via test_deletion) ← Just_a_nested_roll_back (via auto-name)
    # This exercises the while-loop branch at build_joins.jl:L238-L259.
    q = M.Result.objects
    q.values("resultid", "test_deletion__just_a_nested_roll_back__description")
    q.filter("test_deletion__just_a_nested_roll_back__description" => "nested-value")

    insp = q |> inspect_query
    sql = insp[:sql_text]

    # Must produce at least two JOINs (test_deletion + nested)
    join_count = count("JOIN", sql)
    @test join_count >= 2
    # Both tables must appear
    @test match(r"JOIN.*?just_a_test_deletion.*?ON"s, sql) !== nothing
    @test match(r"JOIN.*?just_a_nested_roll_back.*?ON"s, sql) !== nothing
    # Parameter ends up in :where
    @test insp[:parameter_buckets][:where] == ["nested-value"]
    # Placeholder count matches parameter count
    @test count(==('?'), sql) == length(insp[:parameters])
end

@testset "Related Objects - on() with second related_name (test_deletion2)" begin
    # on() against the second reverse relation must route parameters to :join bucket.
    q = M.Result.objects
    q.on("test_deletion2", "name" => "rev2-value")
    q.filter("resultid__@in" => [1, 2])
    q.values("resultid", "test_deletion2__name")

    insp = q |> inspect_query
    sql = insp[:sql_text]

    @test insp[:parameter_buckets][:join] == ["rev2-value"]
    @test insp[:parameter_buckets][:where] == [1, 2]
    @test contains(sql, "LEFT JOIN")
    @test match(r"JOIN.*?just_a_test_deletion.*?ON.*?name.*?WHERE"s, sql) !== nothing
end

@testset "Related Objects - on() with chained reverse path" begin
    # on() through a chained reverse path: Result → test_deletion → nested. #973: written on the hop
    # that owns `description` (a key reaching past `test_deletion` is refused); on() builds that hop.
    q = M.Result.objects
    q.on("test_deletion__just_a_nested_roll_back", "description" => "chain-on-value")
    q.filter("resultid" => 1)
    q.values("resultid", "test_deletion__name")

    insp = q |> inspect_query
    sql = insp[:sql_text]

    @test "chain-on-value" in insp[:parameter_buckets][:join]
    @test 1 in insp[:parameter_buckets][:where]
    @test contains(sql, "LEFT JOIN")
end

# ─────────────────────────────────────────────────────────────────────────────
# UPDATE anti-join alignment: reverse LEFT JOIN + IS NULL must not collapse into
# an impossible implicit-inner-join WHERE clause during UPDATE rendering.
# The SQL targets base-table primary keys through a subquery so the same anti-join semantics seen by
# count()/list() are preserved for updates. Since #765 that selection is ANDed with a correlated
# EXISTS fence on the target alias (PostgreSQL does not re-check the subquery under a row lock), and
# the fence keeps the LEFT JOIN too — so both halves must, or the conjunction narrows the row set.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - UPDATE reverse anti-join uses PK subquery" begin
    q = M.Result.objects
    q.filter("resultid__@in" => [1, 2, 3], "test_deletion__id__@isnull" => true)

    insp = q.update("points" => 25, show_query=:inspection)
    sql = insp[:sql_text]

    @test contains(sql, "UPDATE \"result\" AS \"Tb\"")
    @test contains(sql, "SET \"points\" = ?")
    @test contains(sql, "WHERE \"Tb\".\"resultid\" IN (SELECT DISTINCT \"Tb\".\"resultid\"")
    @test contains(sql, ")\n  AND EXISTS (SELECT 1 FROM (SELECT 1) AS \"__pormg_anchor\"")
    # Both halves keep the LEFT JOIN; in the fence it hangs off the OUTER target row — the
    # correlation that makes it re-checkable.
    @test count("LEFT JOIN \"just_a_test_deletion\" AS \"Tb_1\" ON \"Tb\".\"resultid\" = \"Tb_1\".\"test_result\"", sql) == 2
    @test contains(sql, "\"Tb_1\".\"id\" IS NULL")
    @test !contains(sql, "FROM \"just_a_test_deletion\" AS \"Tb_1\"\n      WHERE \"Tb\".\"resultid\" = \"Tb_1\".\"test_result\"")

    @test insp[:parameter_buckets][:update] == [25]
    # Selection then fence: the filter binds once per half, in text order (#765).
    @test insp[:parameter_buckets][:where] == [1, 2, 3, 1, 2, 3]
    @test insp[:parameters] == [25, 1, 2, 3, 1, 2, 3]
    @test count(==('?'), sql) == length(insp[:parameters])
end

# ─────────────────────────────────────────────────────────────────────────────
# UPDATE forward-FK anti-join alignment: base FK is present, joined target row
# is missing, and the update clears the base FK. This covers the
# race_entry_id / race_entry__id__@isnull repair query shape.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - UPDATE forward FK anti-join clears base FK" begin
    q = M.Just_a_test_deletion.objects
    q.filter(
        "id__@in" => [1, 2, 3],
        "test_result__@isnull" => false,
        "test_result__resultid__@isnull" => true,
    )

    insp = q.update("test_result" => nothing, show_query=:inspection)
    sql = insp[:sql_text]

    @test contains(sql, "UPDATE \"just_a_test_deletion\" AS \"Tb\"")
    @test contains(sql, "SET \"test_result\" = ?")
    @test contains(sql, "WHERE \"Tb\".\"id\" IN (SELECT DISTINCT \"Tb\".\"id\"")
    @test contains(sql, ")\n  AND EXISTS (SELECT 1 FROM (SELECT 1) AS \"__pormg_anchor\"")
    @test count("LEFT JOIN \"result\" AS \"Tb_1\"", sql) == 2
    @test contains(sql, "\"Tb\".\"test_result\" = \"Tb_1\".\"resultid\"")
    @test contains(sql, "\"Tb\".\"test_result\" IS NOT NULL")
    @test contains(sql, "\"Tb_1\".\"resultid\" IS NULL")
    @test !contains(sql, "FROM \"result\" AS \"Tb_1\"\n      WHERE \"Tb\".\"test_result\" = \"Tb_1\".\"resultid\"")

    @test length(insp[:parameter_buckets][:update]) == 1
    @test ismissing(insp[:parameter_buckets][:update][1])
    @test insp[:parameter_buckets][:where] == [1, 2, 3, 1, 2, 3]   # selection, then fence (#765)
    @test length(insp[:parameters]) == 7
    @test ismissing(insp[:parameters][1])
    @test insp[:parameters][2:7] == [1, 2, 3, 1, 2, 3]
    @test count(==('?'), sql) == length(insp[:parameters])
end

# ─────────────────────────────────────────────────────────────────────────────
# UPDATE joined SET expressions: keep UPDATE FROM
# When SET reads a joined-table column, the joined alias must remain visible in
# the UPDATE statement. The PK-subquery path is only safe for base-table SET
# values, so this protects cross-table update expressions from regressing.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - UPDATE joined SET keeps FROM path" begin
    q = M.Just_a_test_deletion.objects
    q.on("test_result", join_type = "INNER")   # `test_result` is nullable: a LEFT join is refused here (#1430)
    q.filter("id" => 1)

    insp = q.update("name" => F("test_result__driverid__forename"), show_query=:inspection)
    sql = insp[:sql_text]

    @test contains(sql, "UPDATE \"just_a_test_deletion\" AS \"Tb\"")
    @test contains(sql, "SET \"name\" = \"Tb_2\".\"forename\"")
    @test contains(sql, "FROM \"result\" AS \"Tb_1\", \"driver\" AS \"Tb_2\"")
    @test contains(sql, "\"Tb\".\"test_result\" = \"Tb_1\".\"resultid\"")
    @test contains(sql, "\"Tb_1\".\"driverid\" = \"Tb_2\".\"driverid\"")
    @test !contains(sql, "WHERE \"Tb\".\"id\" IN (")

    @test insp[:parameter_buckets][:update] == []
    @test insp[:parameter_buckets][:where] == [1]
    @test insp[:parameters] == [1]
end

@testset "Related Objects - Error message lists related_objects keys" begin
    # When a column is not found, the error message should list available related_objects.
    # Result has related_objects including test_deletion, test_deletion2,
    # test_deletion_set_null, and test_deletion_set_default.
    q = M.Result.objects
    err = nothing
    try
        q.values("nonexistent_reverse__name")
        q.filter("nonexistent_reverse__name" => "x")
        q |> inspect_query
    catch e
        err = e
    end

    @test err !== nothing
    err_msg = string(err)
    # The error should mention the available related_objects
    @test contains(err_msg, "test_deletion") || contains(err_msg, "related")
end

@testset "Related Objects - set_models idempotency" begin
    # Calling set_models twice should not duplicate related_objects entries.
    # Save current state.
    original_ro = deepcopy(M.Result.related_objects)

    # Re-register models (simulates module reload)
    PormG.Models.set_models(M, "mock_sl_path")

    # related_objects should be identical (not doubled)
    @test M.Result.related_objects == original_ro
    @test length(M.Result.related_objects) == length(original_ro)

    # Verify the expected keys still exist
    @test haskey(M.Result.related_objects, "test_deletion")
    @test haskey(M.Result.related_objects, "test_deletion2")
    @test haskey(M.Result.related_objects, "test_deletion_set_null")
    @test haskey(M.Result.related_objects, "test_deletion_set_default")
end

@testset "set_models resolves string FK targets (#62)" begin
    # Fast, DB-free guard for the runtime write-back: `M` was registered via
    # set_models above, and Db_column_pk_strchild_scratch declares its FK with the
    # model-name STRING "Db_column_pk_scratch". set_models must resolve and write it
    # back to `.to` so fk_target_column honors the parent's renamed PK db_column.
    fk = M.Db_column_pk_strchild_scratch.fields["parent"]
    @test fk.to isa PormG.PormGModel                       # string target → resolved model
    @test fk.to === M.Db_column_pk_scratch                 # resolved to the correct model
    @test PormG.Models.fk_target_column(fk) == "pk_code"   # → parent's db_column, not "code"
end

@testset "set_models throws on an unresolvable string FK target (#62)" begin
    # #62 restructured set_models' resolution (try/catch → _resolve_target_model + explicit
    # throw); the strict error must remain — a string target naming a model that is not
    # defined in the module raises ModelDefinitionError rather than silently skipping.
    BadChild = PormG.Models.ModelType(
        name = "bad_fk_child",
        fields = PormG.OrderedCollections.OrderedDict(
            "id" => PormG.Models.IDField(),
            "parent" => PormG.Models.ForeignKey("NoSuchModelXYZ", on_delete="CASCADE", null=true),
        ),
        field_names = ["id", "parent"]
    )
    bad_mod = Module(:bad_fk_target_module)
    Core.eval(bad_mod, :(const BadChild = $BadChild))
    @test_throws PormG.ModelDefinitionError PormG.Models.set_models(bad_mod, "mock_sl_path")
end

# `set_models` has several other ModelDefinitionError sites (duplicate related_name, strict FK
# target resolution), so a bare @test_throws would pass on a fixture typo for the wrong reason.
# Assert the cause, not just the type. At file scope because both the #287 testset below and the
# #303 aggregation testsets after it use it.
function _set_models_error(mod)
    try
        PormG.Models.set_models(mod, "mock_sl_path")
        nothing
    catch e
        e
    end
end

@testset "set_models rejects contradictory on_delete declarations (#287)" begin
    # Both checks existed in set_models as `@error` logs: they named the contradiction and then
    # let the broken model through, so it resurfaced later as a mangled UPDATE (SET_DEFAULT with
    # no default renders a bare NULL) or a database constraint violation. #287 made them throws.
    # Nothing pinned either behaviour before this testset.
    function _on_delete_mod(modname::Symbol, make_fk)
        parent = PormG.Models.ModelType(
            name = "od_parent_$(modname)",
            fields = PormG.OrderedCollections.OrderedDict("id" => PormG.Models.IDField()),
            field_names = ["id"]
        )
        child = PormG.Models.ModelType(
            name = "od_child_$(modname)",
            fields = PormG.OrderedCollections.OrderedDict("id" => PormG.Models.IDField(), "parent" => make_fk(parent)),
            field_names = ["id", "parent"]
        )
        mod = Module(modname)
        Core.eval(mod, :(const Parent = $parent))
        Core.eval(mod, :(const Child = $child))
        Core.eval(mod, PormG.Models._model_set_declaration([:Parent, :Child]))   # #1602: the model set
        return mod
    end

    # SET_NULL on a field that cannot hold NULL.
    sn_bad = _on_delete_mod(:od_set_null_bad, p -> PormG.Models.ForeignKey(p,
        pk_field = "id", on_delete = "SET_NULL", null = false, related_name = "od_sn_bad"))
    sn_err = _set_models_error(sn_bad)
    @test sn_err isa PormG.ModelDefinitionError
    @test occursin("SET_NULL", sprint(showerror, sn_err))
    @test occursin("null=true", sprint(showerror, sn_err))

    # SET_DEFAULT with nothing to set it to.
    sd_bad = _on_delete_mod(:od_set_default_bad, p -> PormG.Models.ForeignKey(p,
        pk_field = "id", on_delete = "SET_DEFAULT", null = true, related_name = "od_sd_bad"))
    sd_err = _set_models_error(sd_bad)
    @test sd_err isa PormG.ModelDefinitionError
    @test occursin("SET_DEFAULT", sprint(showerror, sd_err))
    @test occursin("default", sprint(showerror, sd_err))

    # Discrimination: a guard that fires on everything proves nothing. The same two shapes with
    # the contradiction resolved must still register cleanly.
    sn_ok = _on_delete_mod(:od_set_null_ok, p -> PormG.Models.ForeignKey(p,
        pk_field = "id", on_delete = "SET_NULL", null = true, related_name = "od_sn_ok"))
    @test PormG.Models.set_models(sn_ok, "mock_sl_path") === nothing

    sd_ok = _on_delete_mod(:od_set_default_ok, p -> PormG.Models.ForeignKey(p,
        pk_field = "id", on_delete = "SET_DEFAULT", default = 1, null = true, related_name = "od_sd_ok"))
    @test PormG.Models.set_models(sd_ok, "mock_sl_path") === nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# set_models: every on_delete contradiction is reported in ONE error (#303)
# #287 made the two guards throw, but on the FIRST contradiction — so a legacy database
# introspected into models (#292 gave PostgreSQL introspection `on_delete` for the first time)
# took one generate → set_models → fix one column → regenerate cycle per contradiction, for
# problems that were all visible on the first pass. The fixture below carries THREE contradictions
# across TWO models, and the assertions demand all three by name plus the count: an assertion that
# only checked the first name would pass against the pre-#303 first-throw behaviour and prove
# nothing.
# ─────────────────────────────────────────────────────────────────────────────
@testset "set_models reports every on_delete contradiction at once (#303)" begin
    parent = PormG.Models.ModelType(
        name = "od303_parent",
        fields = PormG.OrderedCollections.OrderedDict("id" => PormG.Models.IDField()),
        field_names = ["id"]
    )
    # Model A: TWO contradictions on ONE model — one of each rule. Proves the walk does not stop
    # at the first offending FIELD. `ok_fk` is the discrimination control (assertion 5).
    child_a = PormG.Models.ModelType(
        name = "od303_child_a",
        fields = PormG.OrderedCollections.OrderedDict(
            "id"        => PormG.Models.IDField(),
            "bad_null"  => PormG.Models.ForeignKey(parent, pk_field = "id",
                             on_delete = "SET_NULL",    null = false, related_name = "od303_a_null"),
            "bad_deflt" => PormG.Models.ForeignKey(parent, pk_field = "id",
                             on_delete = "SET_DEFAULT", null = true,  related_name = "od303_a_deflt"),
            "ok_fk"     => PormG.Models.ForeignKey(parent, pk_field = "id",
                             on_delete = "CASCADE",     null = true,  related_name = "od303_a_ok"),
        ),
        field_names = ["id", "bad_null", "bad_deflt", "ok_fk"]
    )
    # Model B: a THIRD contradiction on a DIFFERENT model. Proves the walk does not stop at the
    # first offending MODEL either — the two axes fail independently.
    child_b = PormG.Models.ModelType(
        name = "od303_child_b",
        fields = PormG.OrderedCollections.OrderedDict(
            "id"       => PormG.Models.IDField(),
            "bad_null" => PormG.Models.ForeignKey(parent, pk_field = "id",
                            on_delete = "SET_NULL", null = false, related_name = "od303_b_null"),
        ),
        field_names = ["id", "bad_null"]
    )
    mod = Module(:od303_many_contradictions)
    Core.eval(mod, :(const Parent  = $parent))
    Core.eval(mod, :(const Child_a = $child_a))
    Core.eval(mod, :(const Child_b = $child_b))
    Core.eval(mod, PormG.Models._model_set_declaration([:Parent, :Child_a, :Child_b]))   # #1602

    err = _set_models_error(mod)
    # Registration must still FAIL, and with the same type — #303 changed the message, not the
    # taxonomy. A collector downgraded to `@warn` returns nothing here and fails on this line.
    @test err isa PormG.ModelDefinitionError
    # `showerror` prints `.msg` verbatim (exceptions.jl); ANSI is decided once in the constructor
    # from `Base.have_color`, and `Pkg.test` forwards --color=yes. So every token matched below
    # must be CONTIGUOUS in the message — never split by an escape sequence.
    msg = sprint(showerror, err)

    # 1. EVERY offending model.field pair is named. Asserting only one would pass against the
    #    pre-#303 first-throw behaviour, which is exactly the trap #303 calls out.
    @test occursin("od303_child_a.bad_null",  msg)
    @test occursin("od303_child_a.bad_deflt", msg)
    @test occursin("od303_child_b.bad_null",  msg)

    # 2. The COUNT is right AND is stated. One `→` per entry (the same list shape
    #    DestructiveMigrationError uses), so counting the bullets counts the contradictions.
    #    Pre-#303 there are no bullets at all, so both of these fail hard.
    @test count(==('→'), msg) == 3
    @test occursin("3 contradictory field declarations", msg)

    # 3. Both rules and both remedies survive aggregation — the #287 message content is not lost
    #    when it becomes a list entry.
    @test occursin("SET_NULL", msg)    && occursin("null=true", msg)
    @test occursin("SET_DEFAULT", msg) && occursin("default", msg)

    # 4. Discrimination: the CLEAN foreign key is not listed. A collector that reported every FK
    #    would satisfy every assertion above and be worthless.
    @test !occursin("ok_fk", msg)

    # 5. The rendered (model, field) order. NOT a real pin on the sort: this fixture's natural
    #    walk order already happens to match the sorted order, so it passes with the sort removed
    #    (measured). It documents the expected shape end-to-end; the testset below is what
    #    actually fails when the sort goes, by feeding the renderer an order a Dict walk cannot
    #    produce on demand.
    @test findfirst("od303_child_a.bad_deflt", msg).start <
          findfirst("od303_child_a.bad_null",  msg).start <
          findfirst("od303_child_b.bad_null",  msg).start
end

# ─────────────────────────────────────────────────────────────────────────────
# set_models: the aggregated message has a deterministic order (#303)
# The order cannot be pinned through `set_models` alone: Julia's Dict iteration is deterministic
# for a fixed insertion sequence, so dropping the sort might well reproduce the same order there
# and leave the end-to-end ordering assertion inert. The sort therefore lives in
# `_render_contradictions`, which is pure, and this testset feeds it a deliberately WRONG order —
# the one input a Dict walk can never produce on demand. Removing the `sort` fails here every run.
# ─────────────────────────────────────────────────────────────────────────────
@testset "aggregated contradictions render in a deterministic order (#303)" begin
    MC = PormG.Models.ModelContradiction
    cs = [
        MC("od_z_model", "a_field", "problem Z", "Fix Z."),   # wrong model first
        MC("od_a_model", "z_field", "problem Y", "Fix Y."),   # wrong field order within a model
        MC("od_a_model", "a_field", "problem X", "Fix X."),
    ]
    msg = PormG.Models._render_contradictions(cs, @__MODULE__)

    @test findfirst("od_a_model.a_field", msg).start <
          findfirst("od_a_model.z_field", msg).start <
          findfirst("od_z_model.a_field", msg).start

    # `sort`, not `sort!`: this runs on the error path and must not reorder a vector the caller
    # (or a debugger stopped at the throw) still holds.
    @test cs[1].model == "od_z_model"

    # Single-violation rendering keeps the same list shape — one entry is still a list, so there
    # is no second code path that only the rare case exercises and only the rare case can rot.
    one = PormG.Models._render_contradictions([cs[1]], @__MODULE__)
    @test count(==('→'), one) == 1
    @test occursin("1 contradictory field declaration.", one)
end

# ── #64: db_column on M2M / CTE join keys (DB-free render asserts) ─────────────────────────
@testset "M2M join honors db_column on renamed PKs (#64)" begin
    # Both participating models' PKs are renamed (driver code→driver_pk, sponsor code→sponsor_pk).
    # The through-table join must target the physical PK columns, not the field name "code".
    q = M.M2m_rpk_driver_scratch.objects
    q.filter("sponsors__name" => "Petrolux")
    q.values("driverref")
    q.distinct()   # #1002: a to-many filter alone is refused; the join keys below are unchanged
    sql = inspect_query(q)[:sql_text]
    @test occursin("\"driver_pk\"", sql)    # owner PK resolved → through-join key_a
    @test occursin("\"sponsor_pk\"", sql)   # related PK resolved → related-join key_b
    @test !occursin("\"code\"", sql)        # the bare field name is never a join column
end

@testset "CTE join honors db_column on a renamed PK (#64)" begin
    # Self-CTE over a renamed-PK model. The main physical-table join key resolves code→pk_code;
    # the CTE side stays the field-name alias ("code" = the CTE's output column).
    cte = M.Db_column_pk_scratch.objects
    cte.values("code", "label")
    main = M.Db_column_pk_scratch.objects
    main.with("rpk_cte" => cte, join_field="code" => "code")
    main.values("label", "cval" => CTE("rpk_cte", "label"))
    sql = inspect_query(main)[:sql_text]
    @test occursin("pk_code\" =", sql)      # main physical-table join key resolved (key_a)
end

# What it tests: every many-to-many relation registration builds records both sides as models
#   (`owner_model_resolved` / `related_model_resolved`), so the join builder reads them and never looks
#   a side up by binding or name (#1601). No SQL.
# Why it matters: `_resolve_m2m_side_model` used to re-resolve each side at query time, by binding and
#   then by a scan of the module's models; it is deleted, and these slots are what replaced it.
@testset "a many-to-many relation records both sides as models at registration (#64, #1601)" begin
    for m in PormG.Models.get_all_models(M), (accessor, rel) in m.cache.many_to_many
        @test rel.owner_model_resolved isa PormG.PormGModel
        @test rel.related_model_resolved isa PormG.PormGModel
    end
end

@testset "Related Objects - Auto-generated related_name key format" begin
    # Just_a_nested_roll_back has a SINGLE relation to Just_a_test_deletion with no explicit
    # related_name, so it takes the lone-relation arm of the derivation: the lowercased model name of
    # Just_a_nested_roll_back, bare. #396 changed only the other arm — a model with two or more
    # relations to one target now suffixes every one of them with the field name — so this key is
    # deliberately unchanged and this testset is the negative control for that.
    @test haskey(M.Just_a_test_deletion.related_objects, "just_a_nested_roll_back")
    @test !haskey(M.Just_a_test_deletion.related_objects, "just_a_nested_roll_back_test")

    # Verify the relation structure. This was a bare 4-tuple until #343; the 4th slot (the child's
    # own PK) is gone with it, unread by anything, and two slots were ADDED that no string function
    # could have reconstructed from the other three.
    entry = M.Just_a_test_deletion.related_objects["just_a_nested_roll_back"]
    @test entry isa PormG.Models.ReverseRelation
    @test entry.fk_field == :test                     # FK field name in Just_a_nested_roll_back
    @test entry.target_pk == :id                      # pk_field referenced in the FK definition
    @test entry.model_name == :just_a_nested_roll_back # child's LOGICAL name — lowercase by #300

    # #343: the binding and the resolved model. Here the binding happens to equal
    # `uppercasefirst(model_name)`, which is exactly why the old reconstruction survived this long —
    # every model in this fixture is spelled that way. See test_reverse_join_mixed_case_binding.jl
    # for the shape that is NOT recoverable by respelling.
    @test entry.binding === :Just_a_nested_roll_back
    @test entry.model_resolved === M.Just_a_nested_roll_back
end

@testset "Related Objects - Duplicate related_name rejection" begin
    # Creating two ForeignKeys to the same target model with the same related_name
    # should raise a ModelDefinitionError during set_models.
    DupParent = PormG.Models.ModelType(
        name = "dup_parent",
        fields = PormG.OrderedCollections.OrderedDict(
            "id" => PormG.Models.IDField()
        ),
        field_names = ["id"]
    )

    DupChild = PormG.Models.ModelType(
        name = "dup_child",
        fields = PormG.OrderedCollections.OrderedDict(
            "id" => PormG.Models.IDField(),
            "fk1" => PormG.Models.ForeignKey(DupParent, pk_field="id", on_delete="CASCADE", null=true, related_name="same_name"),
            "fk2" => PormG.Models.ForeignKey(DupParent, pk_field="id", on_delete="CASCADE", null=true, related_name="same_name")
        ),
        field_names = ["id", "fk1", "fk2"]
    )

    # Create a temporary module with these models
    dup_mod = Module(:dup_test_module)
    Core.eval(dup_mod, :(const DupParent = $DupParent))
    Core.eval(dup_mod, :(const DupChild = $DupChild))
    Core.eval(dup_mod, PormG.Models._model_set_declaration([:DupParent, :DupChild]))   # #1602

    # set_models should reject the duplicate related_name
    dup_err = @test_throws PormG.ModelDefinitionError PormG.Models.set_models(dup_mod, "mock_sl_path")

    # #396: the message names BOTH ends of the collision and the name they collide on. It used to
    # name the model twice ("The related_name same_name in the model dup_child is already defined")
    # and neither field, which on a self-relation read as the model colliding with itself. Which of
    # fk1/fk2 registers first is `Dict` hash order, so both spellings are asserted rather than one.
    dup_msg = dup_err.value.msg
    @test occursin("same_name", dup_msg)
    @test occursin("dup_child.fk1", dup_msg)
    @test occursin("dup_child.fk2", dup_msg)
    @test occursin("dup_parent", dup_msg)
end

@testset "Delete Graph - Circular dependency detection" begin
    # The delete planner topologically sorts model dependencies before execution.
    # A cycle must raise immediately rather than producing an invalid delete order.
    CycleA = PormG.Models.Model("cycle_delete_a",
        id = PormG.Models.IDField(),
        name = PormG.Models.CharField()
    )
    CycleB = PormG.Models.Model("cycle_delete_b",
        id = PormG.Models.IDField(),
        name = PormG.Models.CharField()
    )

    deps = Dict{PormG.PormGModel, Set{PormG.PormGModel}}(
        CycleA => Set{PormG.PormGModel}([CycleB]),
        CycleB => Set{PormG.PormGModel}([CycleA]),
    )

    err = try
        PormG.QueryBuilder.topological_sort(deps)
        nothing
    catch e
        e
    end

    @test err isa PormGError
    @test occursin("circular dependency", lowercase(sprint(showerror, err)))

    # Pin the dispatch contract: Julia infers Dict{ModelType,...} (concrete) when keys are
    # constructed without an explicit type annotation. topological_sort must NOT have a method
    # for the concrete type — callers must supply the abstract-typed dict or get a MethodError.
    @test_throws MethodError PormG.QueryBuilder.topological_sort(
        Dict(CycleA => Set([CycleB]), CycleB => Set([CycleA]))
    )
end

# =============================================================================
# F-expression date arithmetic with explicit Julia duration types (#25) — SQLite.
#
# SQLite rendering contract: `F(date) ± <period>` becomes a wrapper with one
# `'<sign>' || ? || ' <unit>'` modifier per component. The wrapper is the CANONICAL
# TIMESTAMP form when any sub-day unit is present OR the column is TIMESTAMP/TIMESTAMPTZ
# (to preserve time-of-day), otherwise `date()`. Weeks have no SQLite modifier and are
# expressed as days (×7). The sign is baked into each modifier so subtraction binds a
# positive magnitude. The typed-PostgreSQL counterpart is pinned in test_operators.jl;
# this locks the placeholder/bucket parity so the two dialects can't silently diverge.
#
# #527 changed what "the timestamp wrapper" spells. It was SQLite's own `datetime(...)`, which emits
# `YYYY-MM-DD HH:MM:SS` — a format no `DateTimeField` value can ever equal, because the column holds
# the canonical `YYYY-MM-DDTHH:MM:SS.sss+00:00` (#79) and SQLite compares TEXT lexicographically. A
# space (0x20) sorts below `T` (0x54), so the mismatch was not merely "equality fails": every
# wrapped value was systematically LESS than the same instant in stored form, biasing `<` and `>`
# silently. It is now `strftime('%Y-%m-%dT%H:%M:%f+00:00', ...)`, whose output IS the stored form.
#
# `date()` is untouched on purpose — its output already equals `Models.format_date_sql`'s, so the
# DATE path had nothing to reconcile. Every `date(` assertion below is therefore a control, not a
# leftover: it proves the fix did not upgrade the whole family.
# =============================================================================
@testset "F-expression date arithmetic — SQLite date()/canonical strftime() (#25, #527)" begin
    # #527 — the canonical timestamp wrapper's rendered prefix. Spelled literally rather than
    # interpolated from `Dialect.SQLITE_CANONICAL_DATETIME_MASK`, because that constant is the thing
    # under test: a test built from it would agree with whatever value it is ever given.
    TS_WRAPPER = "strftime('%Y-%m-%dT%H:%M:%f+00:00', "

    # Render a values() projection and return the inspection dict.
    render(model, expr) = begin
        q = model.objects
        q.values("shifted" => expr)
        q |> inspect_query
    end

    @testset "DATE field → date(); DAY offset" begin
        insp = render(M.Driver, F("dob") + Day(30))
        sql = insp[:sql_text]
        @test contains(sql, "date(\"Tb\".\"dob\", '+' || ? || ' days')")
        @test !contains(sql, TS_WRAPPER)                  # a pure DATE + day stays on date()
        @test count(==('?'), sql) == 1                    # one placeholder == one component
        @test insp[:parameters] == [30]
        @test 30 in insp[:parameter_buckets][:select]     # values() projection → :select bucket
    end

    @testset "TIMESTAMPTZ field → canonical strftime() via the column-type trigger" begin
        # Day is NOT a sub-day unit, so the timestamp wrapper here can come ONLY from the TIMESTAMPTZ
        # column type — this is the discriminating case that actually exercises the `ftype` branch.
        # Without it the row would render date() and silently truncate the stored time-of-day.
        insp = render(M.Django_contract_scratch, F("event_time") + Day(1))
        @test contains(insp[:sql_text], TS_WRAPPER * "\"Tb\".\"event_time\", '+' || ? || ' days')")
        @test !contains(insp[:sql_text], "date(\"Tb\".\"event_time\"")
        @test insp[:parameters] == [1]
    end

    @testset "Chained arithmetic on a TIMESTAMP column stays a timestamp (no truncation)" begin
        # `F(event_time) + Day(1) + Day(2)` nests: the outer call sees a nested FExpression as its
        # field_name, and must resolve THROUGH it to the rooted TIMESTAMP column. If it fell back to
        # date(), the outer wrapper would drop the time-of-day the inner one preserved and diverge
        # from PostgreSQL (which keeps the full timestamp).
        insp = render(M.Django_contract_scratch, F("event_time") + Day(1) + Day(2))
        sql = insp[:sql_text]
        @test !contains(sql, "date(" * TS_WRAPPER)                        # the truncating shape must NOT appear
        @test contains(sql, TS_WRAPPER * TS_WRAPPER * "\"Tb\".\"event_time\"")   # nesting preserves time
        @test insp[:parameters] == [1, 2]
    end

    @testset "Sub-day unit forces the timestamp wrapper even on a DATE column" begin
        # event_date is DATE, but adding hours must not truncate to a date. #527 also makes the
        # matching BIND follow this promotion (`test_f_date_operands.jl`); here it is the render half.
        insp = render(M.Django_contract_scratch, F("event_date") + Hour(6))
        @test contains(insp[:sql_text], TS_WRAPPER * "\"Tb\".\"event_date\", '+' || ? || ' hours')")
        @test insp[:parameters] == [6]
    end

    @testset "Compound interval → one modifier per component (largest→smallest)" begin
        insp = render(M.Django_contract_scratch, F("event_date") + (Month(1) + Day(15)))
        @test contains(insp[:sql_text],
            "date(\"Tb\".\"event_date\", '+' || ? || ' months', '+' || ? || ' days')")
        @test count(==('?'), insp[:sql_text]) == 2
        @test insp[:parameters] == [1, 15]
    end

    @testset "Subtraction bakes the sign; magnitudes stay positive" begin
        insp = render(M.Django_contract_scratch, F("event_date") - (Month(1) + Day(15)))
        @test contains(insp[:sql_text],
            "date(\"Tb\".\"event_date\", '-' || ? || ' months', '-' || ? || ' days')")
        @test insp[:parameters] == [1, 15]                # bound values are the absolute magnitudes
    end

    @testset "Weeks are expressed as days (SQLite has no 'weeks' modifier)" begin
        insp = render(M.Django_contract_scratch, F("event_date") + Week(2))
        @test contains(insp[:sql_text], "date(\"Tb\".\"event_date\", '+' || ? || ' days')")
        @test insp[:parameters] == [14]                   # 2 weeks × 7
    end

    @testset "Joined date field resolves to date() (left_side rendered before type lookup)" begin
        # raceid__date joins result→race; the join must render (populating the field-type cache)
        # BEFORE the date()/datetime() choice, or the joined column degrades to the unknown default.
        insp = render(M.Result, F("raceid__date") + Day(30))
        sql = insp[:sql_text]
        @test contains(sql, "date(\"Tb_1\".\"date\", '+' || ? || ' days')")
        @test contains(sql, "INNER JOIN \"race\"")
        @test insp[:parameters] == [30]
    end

    @testset "Interval(\"01:30:00\") → the timestamp wrapper with hours+minutes" begin
        insp = render(M.Django_contract_scratch, F("event_time") + Interval("01:30:00"))
        @test contains(insp[:sql_text],
            TS_WRAPPER * "\"Tb\".\"event_time\", '+' || ? || ' hours', '+' || ? || ' minutes')")
        @test insp[:parameters] == [1, 30]
    end

    # ─────────────────────────────────────────────────────────────────────────
    # #527 — the assertions that give the wrapper its POINT. Everything above pins which wrapper is
    # chosen; these pin that the chosen wrapper's output is a representation stored values actually
    # have. Without them the contract is satisfiable by any pair of function names.
    # ─────────────────────────────────────────────────────────────────────────

    @testset "#527: the mask is the model layer's canonical format, character for character" begin
        # The decisive assertion of the whole fix. `strftime` emits whatever mask it is handed, so
        # the wrapper is only correct if that mask reproduces `Models.format_timezone_sql`'s output
        # exactly — one character of drift and the comparison silently matches nothing again, which
        # is the #527 defect wearing a different function name.
        #
        # Cross-checked against the FORMATTER's real output rather than against a hand-written twin,
        # so a change to `DATETIME_FORMAT` fails here instead of quietly re-opening the bug. SQLite's
        # `%f` is `SS.SSS`, and the `+00:00` is honest because every PormG write path canonicalizes
        # to UTC (`Models.validate_timezone`) before the value is ever stored.
        canonical = PormG.Models.format_timezone_sql(DateTime(1991, 10, 6, 14, 30, 0))
        @test canonical == "1991-10-06T14:30:00.000+00:00"

        mask = PormG.Dialect.SQLITE_CANONICAL_DATETIME_MASK
        @test mask == "'%Y-%m-%dT%H:%M:%f+00:00'"
        # Substituting SQLite's own field codes for that instant must land back on the formatter's
        # string — the literal separators, the `T`, and the offset all have to line up.
        rendered = replace(strip(mask, '\''),
            "%Y" => "1991", "%m" => "10", "%d" => "06",
            "%H" => "14", "%M" => "30", "%f" => "00.000")
        @test rendered == canonical

        # And the wrapper the renderer emits is built from that same constant, not a second copy.
        insp = render(M.Django_contract_scratch, F("event_time") + Day(1))
        @test contains(insp[:sql_text], "strftime($(mask), ")
    end

    @testset "#527: integer-days on a TIMESTAMP column no longer truncates to date()" begin
        # The sibling defect, one branch over from the duration path. `F(ts) + 7` is guarded by
        # `_is_date_field`, which answers `true` for TIMESTAMP as well as DATE, and then emitted
        # `date(...)` unconditionally — so a `DateTimeField` lost its time-of-day AND landed in
        # SQLite's own format. Both halves are asserted: the wrapper is the canonical one, and the
        # truncating spelling is absent.
        insp = render(M.Django_contract_scratch, F("event_time") + 7)
        sql = insp[:sql_text]
        @test contains(sql, TS_WRAPPER * "\"Tb\".\"event_time\", '+' || ? || ' days')")
        @test !contains(sql, "date(\"Tb\".\"event_time\"")
        @test insp[:parameters] == [7]

        # The DATE column is the control and must be untouched by that change.
        insp_date = render(M.Driver, F("dob") + 7)
        @test contains(insp_date[:sql_text], "date(\"Tb\".\"dob\", '+' || ? || ' days')")
        @test !contains(insp_date[:sql_text], TS_WRAPPER)
    end

    @testset "#527: the already-canonical backstop keys on the MASK, not on `strftime(`" begin
        # The wrapper choice falls back to sniffing the rendered left side for a left it cannot type.
        # That marker has to be the mask: `Dialect.QUARTER`, `QUADRIMESTER`, `EXTRACT_DATE` and
        # `EXTRACT` all emit `strftime(` too, and none of them yields a timestamp — so a bare
        # `strftime(` marker would read a date-PART expression as already-canonical and skip the
        # wrapper a DATE column still needs.
        insp = render(M.Driver, F("dob__@year") + Day(1))
        sql = insp[:sql_text]
        @test contains(sql, "strftime(")          # the date-part call really is in the left side
        @test !contains(sql, TS_WRAPPER)          # …and it did not masquerade as the canonical form
    end
end

@testset "SQLite: select_for_update is a silent no-op (#26)" begin
    # SQLite has no `SELECT ... FOR UPDATE`. select_for_update() must render WITHOUT any FOR UPDATE
    # clause and must NOT raise, so cross-backend code stays portable — the one intentional
    # PostgreSQL/SQLite divergence for row locking (PostgreSQL rendering lives in test_inspect_query.jl).
    q = M.Result.objects
    q.filter("positionorder" => 1)
    q.select_for_update()
    insp = q |> inspect_query                     # must not throw
    sql = insp[:sql_text]
    @test !contains(sql, "FOR UPDATE")
    @test !contains(sql, "SKIP LOCKED")

    # Even with the full option set, SQLite renders nothing lock-related and never raises.
    q2 = M.Result.objects
    q2.select_for_update(skip_locked = true, no_key = true)
    sql2 = (q2 |> inspect_query)[:sql_text]
    @test !contains(sql2, "FOR UPDATE")
    @test !contains(sql2, "SKIP LOCKED")
    @test !contains(sql2, "NO KEY")

    # DISTINCT + select_for_update is allowed on SQLite (the lock is a no-op) — it must NOT raise,
    # unlike PostgreSQL where the combination is rejected. This is the portability guarantee.
    q3 = M.Result.objects
    q3.distinct(true)
    q3.select_for_update()
    @test contains((q3 |> inspect_query)[:sql_text], "DISTINCT")   # renders fine, no throw

    # The mutual-exclusion validation is backend-independent (it happens at mutation time). Assert
    # the specific cause so an unrelated ArgumentError can't masquerade as a pass.
    excl_err = try
      M.Result.objects.select_for_update(nowait = true, skip_locked = true); nothing
    catch e; e end
    @test excl_err isa PormGError && occursin("mutually exclusive", excl_err.msg)
end



# ─────────────────────────────────────────────────────────────────────────────
# Scalar correlated Subquery (#92): "alias" => Subquery(inner) projected in
# values(), correlated via OuterRef. Verifies the SELECT-list SQL shape: the
# paren-wrapped aliased scalar, the correlation predicate binding the inner
# alias to the OUTER query alias ("Tb"), and Exists(...) rendering as an
# aliased boolean column — the supported fix the #74 fan-out guard points to.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#92) - scalar + Exists column SQL shape" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("driverid"))
    standings.values("t" => Count("driverstandingsid"))

    q = M.Driver.objects
    q.values("surname",
             "n_standings" => Subquery(standings),
             "has_standings" => Exists(standings))

    sql = (q |> inspect_query)[:sql_text]

    # Scalar subquery: paren-wrapped, aggregate inside, correlated against "Tb", aliased.
    @test contains(sql, "(SELECT")
    @test contains(sql, "COUNT(\"R1\".\"driverstandingsid\")")
    @test contains(sql, "\"R1\".\"driverid\" = \"Tb\".\"driverid\"")
    @test contains(sql, ") as \"n_standings\"")
    # Exists column: the EXISTS(SELECT 1 … LIMIT 1) template, aliased as a column.
    @test contains(sql, "EXISTS (SELECT 1")
    @test contains(sql, "LIMIT 1) as \"has_standings\"")
    # No outer aggregate here, so projecting subqueries must NOT force a GROUP BY.
    @test !contains(sql, "GROUP BY")
end

# ─────────────────────────────────────────────────────────────────────────────
# #194 helper: the guard's message carries ANSI so it colorizes in the REPL, and
# `_emsg` only strips it when `Base.have_color` is false. Content assertions must
# therefore compare against the plain text, or they pass locally and fail on a
# color-enabled runner (the split test_docs_error_types.jl records).
# ─────────────────────────────────────────────────────────────────────────────
_g194_plain(e) = replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "")
# NB: deliberately NOT named `_raised` — `test_database_error_boundary.jl` defines one, and the unit
# files include into a shared `Main`, so whichever loads last would silently win.
_g194_raised(f) = try; f(); nothing; catch e; e; end

# ─────────────────────────────────────────────────────────────────────────────
# Grouped-correlation guard (#194) - the dangerous shape: the outer query groups
# by `nationality` while the projected subquery correlates on `driverid`, which
# is NOT in the group set. PostgreSQL refuses this outright; SQLite evaluates the
# subquery against an ARBITRARY row of each group and returns a plausible wrong
# number. PormG refuses it on both backends, at build time, before any SQL runs.
# Replaces the interim coarse @warn this testset used to assert (#92 shipped it).
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#194) - ungrouped correlation raises" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("driverid"))
    standings.values("t" => Count("driverstandingsid"))

    q = M.Driver.objects
    q.values("nationality",                          # GROUP BY nationality …
             "n_drivers" => Count("driverid"),       # … forced by this aggregate
             "n_standings" => Subquery(standings))   # … correlates on the UNGROUPED driverid

    err = _g194_raised(() -> q |> inspect_query)
    @test err isa PormG.QueryBuildError
    plain = _g194_plain(err)
    @test occursin("#194", plain)
    # The acceptance criterion: the message must NAME the ungrouped column, and the projection
    # whose correlation is at fault — a bare "something is ungrouped" is not actionable.
    @test occursin("driverid", plain)
    @test occursin("n_standings", plain)
    # And it must point at the fix, which is the one thing worth taking from Django's auto-grouping.
    @test occursin("values(", plain)
end

# ─────────────────────────────────────────────────────────────────────────────
# Grouped-correlation guard (#194) - the LEGITIMATE shape, and the #92 regression
# it also carries: when the correlation column IS grouped the query must build
# silently (this is the interim warn's false positive being removed), and GROUP BY
# must still reference ONLY the plain column's positional index — a projected
# subquery is a per-row expression, neither groupable nor an outer aggregate.
# Regression: get_select_query used to push every non-aggregate value's index.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#92/#194) - grouped correlation builds, subquery stays out of GROUP BY" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("driverid"))
    standings.values("t" => Count("driverstandingsid"))

    q = M.Driver.objects
    q.values("driverid",                             # index 1 — grouped, and what we correlate on
             "n_drivers" => Count("driverid"),       # index 2 — outer aggregate (forces GROUP BY)
             "n_standings" => Subquery(standings))   # index 3 — must NOT appear in GROUP BY

    insp = @test_logs min_level=Logging.Warn (q |> inspect_query)   # silent: no warn, no raise
    sql = insp[:sql_text]

    m = match(r"GROUP BY\s+([0-9,\s]+)", sql)
    @test m !== nothing                      # the outer aggregate forces a GROUP BY
    @test strip(m.captures[1]) == "1"        # …that references ONLY the plain column
end

# ─────────────────────────────────────────────────────────────────────────────
# Grouped-correlation guard (#194) - THE PLACEMENT PIN. `get_order_query` pushes
# into `instruc.group` as well, for an ORDER BY term the projection does not
# contain, and it runs AFTER the projection is resolved. So `surname` here is
# grouped only by way of order_by — `GROUP BY 1, "Tb"."surname"` — and the query
# is correct. A guard run at the old warn's site (end of get_select_query) sees an
# incomplete group set and refuses it.
#
# If someone "simplifies" the guard back to the select site, THIS is the test that
# turns red. Do not relax it into a raise-assertion.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#194) - a column grouped only via order_by satisfies the guard" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("surname"))
    standings.values("t" => Count("driverstandingsid"))

    q = M.Driver.objects
    q.values("nationality", "n_drivers" => Count("driverid"), "n_standings" => Subquery(standings))
    q.order_by("surname")                            # <- the only thing that groups `surname`

    insp = @test_logs min_level=Logging.Warn (q |> inspect_query)
    sql = insp[:sql_text]
    g = match(r"GROUP BY([^\n]*)", sql)
    @test g !== nothing
    @test occursin("\"Tb\".\"surname\"", g.captures[1])   # order_by's contribution to the group set
end

# ─────────────────────────────────────────────────────────────────────────────
# Grouped-correlation guard (#194) - a WHOLE-TABLE aggregate renders with no
# GROUP BY at all, and is the most broken shape of the lot: PostgreSQL rejects it
# ("subquery uses ungrouped column", measured on PG 16) and SQLite returns one
# arbitrary row's value as if it were the table's. The interim warn tested
# `!isempty(group)` and so never fired here; the guard deliberately does not.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#194) - whole-table aggregate with no GROUP BY also raises" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("driverid"))
    standings.values("t" => Count("driverstandingsid"))

    q = M.Driver.objects
    q.values("n_drivers" => Count("driverid"), "n_standings" => Subquery(standings))

    err = _g194_raised(() -> q |> inspect_query)
    @test err isa PormG.QueryBuildError
    plain = _g194_plain(err)
    @test occursin("driverid", plain)
    # The "grouped by" line must say so rather than printing an empty list.
    @test occursin("none", plain)
end

# ─────────────────────────────────────────────────────────────────────────────
# Grouped-correlation guard (#194) - scope: a FILTER-position Exists is evaluated
# before GROUP BY, so correlating one on an ungrouped column is legal and both
# backends run it. Only a PROJECTED correlation is guarded. Protects against
# over-scoping the recorder to every OuterRef the build resolves.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Exists in a filter under an outer aggregate is not a correlated projection (#194)" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("driverid"))
    standings.values("t" => Count("driverstandingsid"))

    q = M.Driver.objects
    q.values("nationality", "n_drivers" => Count("driverid"))
    q.filter(Exists(standings))                      # WHERE, not SELECT — pre-grouping

    insp = @test_logs min_level=Logging.Warn (q |> inspect_query)
    @test occursin("WHERE EXISTS", insp[:sql_text])
end

# ─────────────────────────────────────────────────────────────────────────────
# Grouped-correlation guard (#194) - a projected Exists is guarded exactly like a
# projected Subquery: it is a correlated per-row expression in the SELECT list,
# and the same arbitrary-row divergence applies.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Exists projection (#194) - ungrouped correlation raises" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("driverid"))

    q = M.Driver.objects
    q.values("nationality", "n_drivers" => Count("driverid"), "has_standings" => Exists(standings))

    err = _g194_raised(() -> q |> inspect_query)
    @test err isa PormG.QueryBuildError
    plain = _g194_plain(err)
    @test occursin("driverid", plain)
    @test occursin("has_standings", plain)
end

# ─────────────────────────────────────────────────────────────────────────────
# Grouped-correlation guard (#194) - `OuterRef("pk")` is normalized to the outer
# model's primary-key field name BEFORE it renders, so it must match a group set
# that names that column literally. Without the normalization the guard would
# compare "pk" against "driverid" and refuse a correct query.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#194) - OuterRef(\"pk\") matches the grouped primary key" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("pk"))
    standings.values("t" => Count("driverstandingsid"))

    q = M.Driver.objects
    q.values("driverid", "n_drivers" => Count("driverid"), "n_standings" => Subquery(standings))

    insp = @test_logs min_level=Logging.Warn (q |> inspect_query)
    @test occursin("\"R1\".\"driverid\" = \"Tb\".\"driverid\"", insp[:sql_text])
end

# ─────────────────────────────────────────────────────────────────────────────
# Grouped-correlation guard (#194) - the message must name the RESOLVED column,
# not what the user typed. `OuterRef("pk")` is the one place the two differ, and
# the fix line is where it matters: "add \"pk\" to values(...)" is not a fix, it
# is a second error — there is no column named `pk`, so following the advice
# literally raises UnknownFieldError. Asserting only that the message contains
# "values(" cannot catch this, which is how it got through the first review.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#194) - the fix line names the resolved column, not \"pk\"" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("pk"))
    standings.values("t" => Count("driverstandingsid"))

    q = M.Driver.objects
    q.values("nationality",                          # grouped by nationality …
             "n_drivers" => Count("driverid"),
             "n_standings" => Subquery(standings))   # … while correlating on the PK

    err = _g194_raised(() -> q |> inspect_query)
    @test err isa PormG.QueryBuildError
    plain = _g194_plain(err)
    # The resolved key name, in the actionable line — paste-able into values(...).
    @test occursin("add \"driverid\" to values(...)", plain)
    # And never the raw spelling as something to project.
    @test !occursin("add \"pk\"", plain)
    # Echoing what the user wrote is still correct in the OuterRef suggestion.
    @test occursin("OuterRef(\"pk\")", plain)
end

# ─────────────────────────────────────────────────────────────────────────────
# Grouped-correlation guard (#194) - `Exists` DISCARDS the inner query's values()
# (`_build_exists_query` empties it), so an OuterRef that appears only there never
# renders and cannot affect the answer. The guard records refs at the point they
# become SQL, so it does not see this one — a static walk over the inner AST would
# have, and would refuse a correct query.
#
# This is the measurement behind choosing a recorder over a collector. If anyone
# reworks the guard into an AST walk, this test turns red.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Exists discards inner values(), so an OuterRef there is not a correlation (#194)" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("driverid"))    # this one renders
    standings.values("t" => Concat("surname", OuterRef("surname")))  # this one is discarded

    q = M.Driver.objects
    q.values("driverid", "n_drivers" => Count("driverid"), "has_standings" => Exists(standings))

    insp = @test_logs min_level=Logging.Warn (q |> inspect_query)
    sql = insp[:sql_text]
    @test occursin("EXISTS (SELECT 1", sql)
    @test !occursin("\"Tb\".\"surname\"", sql)   # the discarded ref really never rendered
end

# ─────────────────────────────────────────────────────────────────────────────
# Mixed-grouping guard (#798) - a JOINED column inside a mixed projection. The
# guard compares a leaf's base column against the group set by rendering the path
# again, which must resolve to the join the projection already built: no second
# join, no new alias, and nothing bound (the marker count still matches). The same
# projection beside a column that does not group `driverid__surname` is refused,
# and an order_by on the path is a group route like any other.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Mixed projection (#798) - a joined column is grouped through its join" begin
    label = () -> Concat("driverid__surname", Value(": "), Count("resultid"))
    baseline = M.Result.objects
    baseline.values("driverid__surname", "n" => Count("resultid"))
    joins(sql) = count("JOIN", sql)

    q = M.Result.objects
    q.values("driverid__surname", "label" => label())
    insp = q |> inspect_query
    sql = insp[:sql_text]
    @test occursin(r"GROUP BY 1\s*$", sql)
    @test joins(sql) == joins((baseline |> inspect_query)[:sql_text])   # the driver join, once
    @test count("?", sql) == length(insp[:parameters])

    q = M.Result.objects
    q.values("constructorid", "label" => label())
    err = _g194_raised(() -> q |> inspect_query)
    @test err isa PormG.QueryBuildError
    plain = _g194_plain(err)
    @test occursin("#798", plain)
    @test occursin("reads the column \"driverid__surname\"", plain)

    q = M.Result.objects
    q.values("constructorid", "label" => label())
    q.order_by("driverid__surname")                  # <- the only thing that groups the path
    @test occursin(r"GROUP BY 1, \"\w+\"\.\"surname\"", (q |> inspect_query)[:sql_text])
end

# ─────────────────────────────────────────────────────────────────────────────
# Mixed-grouping guard (#798) - a TRANSFORMED joined-copy column. The guard must
# peel `Joined("d", "dob__@yyyy_q")` to its base before rendering it: the label
# binds nine values, and the review of #798 caught a render of the whole handle
# that bound them a third time (19 markers, 28 values on SQLite). Grouped by the
# same label or by the base column it builds, with markers and values aligned;
# grouped by neither it is refused.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Mixed projection (#798) - a transformed Joined column is matched, never rendered" begin
    function joined_q(grouped, leaf)
        q = M.Result.objects
        q.cjoin_on("Driver", alias = "d", on = [Joined("d", "driverid") == F("driverid")])
        q.values(grouped, "label" => Concat(leaf, Value(" "), Count("resultid")))
        q
    end
    for (grouped, leaf) in ((Joined("d", "dob__@yyyy_q"), Joined("d", "dob__@yyyy_q")),
                            (Joined("d", "dob"), Joined("d", "dob__@year")))
        insp = joined_q(grouped, leaf) |> inspect_query
        @test occursin(r"GROUP BY 1\s*$", insp[:sql_text])
        @test count("?", insp[:sql_text]) == length(insp[:parameters])
    end
    err = _g194_raised(() -> joined_q("constructorid", Joined("d", "dob__@year")) |> inspect_query)
    @test err isa PormG.QueryBuildError
    @test occursin("reads the column Joined(\"d\", \"dob__@year\")", _g194_plain(err))
end

# ─────────────────────────────────────────────────────────────────────────────
# Grouped-correlation guard (#194) - negative case: a projected Subquery WITHOUT
# an outer aggregate produces no GROUP BY and therefore must build silently. Locks
# the guard to the dangerous combination only, so every plain #92 usage stays
# noise-free. (Named for the interim @warn until #194 replaced it with the guard;
# the assertion is unchanged because "must stay silent" outlived the mechanism.)
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#92/#194) - no outer aggregate, builds silently" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("driverid"))
    standings.values("t" => Count("driverstandingsid"))

    q = M.Driver.objects
    q.values("surname", "n_standings" => Subquery(standings))

    insp = @test_logs min_level=Logging.Warn (q |> inspect_query)   # must be silent
    @test !contains(insp[:sql_text], "GROUP BY")
end

# ─────────────────────────────────────────────────────────────────────────────
# Subquery (#92) - SQLite parameter bucket routing: the inner subquery's own
# filter parameter must land in the :select bucket (the SELECT list precedes
# FROM/JOIN/WHERE in the rendered text), flattening BEFORE the outer :where
# parameter. This is the positional-placeholder correctness core of #92.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#92) - inner params in :select bucket, before :where" begin
    p1_standings = M.Driver_standings.objects
    p1_standings.filter("driverid" => OuterRef("driverid"), "position" => 1)
    p1_standings.values("t" => Count("driverstandingsid"))

    q = M.Driver.objects
    q.filter("surname" => "Senna")
    q.values("surname", "n_p1" => Subquery(p1_standings))

    insp = q |> inspect_query
    buckets = insp[:parameter_buckets]

    @test buckets[:select] == [1]              # inner filter param (position => 1)
    @test buckets[:where] == ["Senna"]         # outer filter param
    @test insp[:parameters] == [1, "Senna"]    # flatten order: :select before :where
    @test count(==('?'), insp[:sql_text]) == 2 # marker count matches parameter count
end

# ─────────────────────────────────────────────────────────────────────────────
# Exists-as-column (#92) - bucket routing: Exists projected in values() renders
# via _build_exists_query in the :select context (a path never exercised before
# #92 — Exists was filter-only). Its inner filter parameter must also land in
# the :select bucket and flatten before the outer :where parameter.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Exists projection (#92) - inner params in :select bucket" begin
    winners = M.Driver_standings.objects
    winners.filter("driverid" => OuterRef("driverid"), "wins__@gt" => 3)
    winners.values("driverstandingsid")

    q = M.Driver.objects
    q.filter("driverid__@lte" => 100)
    q.values("surname", "won_gt3" => Exists(winners))

    insp = q |> inspect_query
    buckets = insp[:parameter_buckets]

    @test buckets[:select] == [3]              # inner Exists filter param (wins > 3)
    @test buckets[:where] == [100]             # outer filter param
    @test insp[:parameters] == [3, 100]        # :select flattens before :where
end

# ─────────────────────────────────────────────────────────────────────────────
# Subquery (#92) + CTE - full bucket interplay: a With CTE param, an inner
# subquery param, and an outer WHERE param must flatten in SQL-clause order
# :cte → :select → :where, matching the rendered text order of a query that
# opens with WITH, then the SELECT list, then WHERE.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#92) - CTE + subquery + where flatten cte→select→where" begin
    races_91 = M.Race.objects.filter("year" => 1991).values("raceid")

    p1_standings = M.Driver_standings.objects
    p1_standings.filter("driverid" => OuterRef("driverid"), "position" => 1)
    p1_standings.values("t" => Count("driverstandingsid"))

    q = M.Result.objects
    _with(q, "r91", races_91, join_field="raceid" => "raceid")
    q.filter("positionorder" => 1)
    q.values("driverid", "n_p1" => Subquery(p1_standings))

    insp = q |> inspect_query
    buckets = insp[:parameter_buckets]

    @test buckets[:cte] == [1991]              # CTE body param
    @test buckets[:select] == [1]              # inner subquery param (position => 1)
    @test buckets[:where] == [1]               # outer filter param (positionorder => 1)
    @test insp[:parameters] == [1991, 1, 1]    # :cte → :select → :where
    @test count(==('?'), insp[:sql_text]) == 3
end

# ─────────────────────────────────────────────────────────────────────────────
# Subquery (#92) - latest-value (non-aggregate) scalar: the inner query's own
# ORDER BY + LIMIT 1 must survive into the rendered subquery — the canonical
# "latest related value per outer row" pattern. With the LIMIT present, no
# multi-row warning may fire.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#92) - latest-value keeps ORDER BY + LIMIT, no warn" begin
    latest_pos = M.Driver_standings.objects
    latest_pos.filter("driverid" => OuterRef("driverid"))
    latest_pos.values("position")
    latest_pos.order_by("-driverstandingsid")
    latest_pos.limit(1)

    q = M.Driver.objects
    q.values("surname", "latest_position" => Subquery(latest_pos))

    # A limit-1 non-aggregate scalar is the supported pattern — assert NO warning fires.
    insp = @test_logs min_level=Logging.Warn (q |> inspect_query)
    sql = insp[:sql_text]

    @test contains(sql, "\"R1\".\"position\"")                       # plain column projection
    @test contains(sql, "ORDER BY \"R1\".\"driverstandingsid\" DESC") # inner ORDER BY preserved
    @test occursin(r"LIMIT \?\s*\n?\) as \"latest_position\""s, sql)   # inner LIMIT inside the paren wrap
    @test insp[:parameters] == [1]                                    # and bound (#46)
end

# ─────────────────────────────────────────────────────────────────────────────
# Subquery (#92) - soft multi-row warning: a NON-aggregate single-column
# subquery with NO LIMIT may match >1 row and would fail at execution with
# "more than one row returned by a subquery used as an expression" — PormG
# warns at build time (mirrors the CTE Cartesian-product warning philosophy).
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#92) - non-aggregate without LIMIT warns" begin
    unlimited = M.Driver_standings.objects
    unlimited.filter("driverid" => OuterRef("driverid"))
    unlimited.values("position")                 # plain column, no order_by/limit

    q = M.Driver.objects
    q.values("surname", "some_position" => Subquery(unlimited))

    @test_logs (:warn, r"non-aggregate column with no LIMIT") match_mode=:any (q |> inspect_query)
end

# ─────────────────────────────────────────────────────────────────────────────
# Subquery (#92) - error paths: the one-column contract (0 or ≥2 projected
# columns throw), alias is mandatory (bare Subquery in values throws), and the
# _values! silent-drop fix (an unsupported "alias" => value pair now throws
# instead of silently vanishing from the projection).
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#92) - error paths" begin
    # ≥2 projected columns → build-time ArgumentError naming the contract.
    two_cols = M.Driver_standings.objects
    two_cols.filter("driverid" => OuterRef("driverid"))
    two_cols.values("points", "wins")
    q_two = M.Driver.objects
    q_two.values("x" => Subquery(two_cols))
    err_two = try q_two |> inspect_query; nothing catch e; e end
    @test err_two isa PormGError && occursin("exactly one column", err_two.msg)

    # No values() on the inner → implicit all-columns projection → same contract error.
    all_cols = M.Driver_standings.objects
    all_cols.filter("driverid" => OuterRef("driverid"))
    q_all = M.Driver.objects
    q_all.values("x" => Subquery(all_cols))
    err_all = try q_all |> inspect_query; nothing catch e; e end
    @test err_all isa PormGError && occursin("exactly one column", err_all.msg)

    # Bare Subquery(...) without an alias pair → rejected at values() time.
    one_col = M.Driver_standings.objects
    one_col.filter("driverid" => OuterRef("driverid"))
    one_col.values("t" => Count("driverstandingsid"))
    err_bare = try M.Driver.objects.values("surname", Subquery(one_col)); nothing catch e; e end
    @test err_bare isa PormGError && occursin("Subquery", err_bare.msg)

    # Silent-drop fix: an unsupported pair value now throws instead of vanishing.
    err_pair = try M.Driver.objects.values("x" => 42); nothing catch e; e end
    @test err_pair isa PormGError && occursin("Invalid values pair", err_pair.msg)

    # Silent-drop fix, function-pair branch: a function that constructs but fails
    # _check_function validation used to be logged + silently dropped — values() returned normally
    # minus the column. It must now propagate the original error. The @error context log still
    # fires first — silence it. The vehicle is an invalid transform on a `Concat` part, which the
    # walk validates. It used to be `Concat("surname", 42)`, whose Int the walk had no arm for; #705
    # made a number a valid operand, so that shape now builds, and this one keeps the property.
    q_fn = M.Driver.objects
    err_fn = Logging.with_logger(Logging.NullLogger()) do
        try q_fn.values("driverid", "broken" => Concat("surname__@nonexistent", Value("x"))); nothing catch e; e end
    end
    @test err_fn isa PormG.FilterError           # propagated, not swallowed
    @test length(q_fn.object.values) == 1        # the failing column was never half-pushed
end

# ─────────────────────────────────────────────────────────────────────────────
# Subquery (#92, #938) - a Subquery projected INSIDE another subquery builds. #92 refused it ("OuterRef
# resolves one level only"); #938 lifted that, because nothing mis-binds: each OuterRef resolves
# against the query immediately around it (Django's rule), and each level renders under its own
# alias. The innermost count correlates to the middle row (`R1`), the middle to the driver (`Tb`).
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#92, #938) - nested projected subquery binds the enclosing level" begin
    innermost = M.Driver_standings.objects
    innermost.filter("driverid" => OuterRef("driverid"))
    innermost.values("t" => Count("driverstandingsid"))

    middle = M.Driver_standings.objects
    middle.filter("driverid" => OuterRef("driverid"))
    middle.values("nested" => Subquery(innermost))    # one column — passes the column check

    q = M.Driver.objects
    q.values("x" => Subquery(middle))

    # `middle` projects a non-aggregate column with no LIMIT, which only warns; silence it.
    sql = Logging.with_logger(Logging.NullLogger()) do
        replace((q |> inspect_query)[:sql_text], r"\s+" => " ")
    end
    @test occursin("WHERE \"R2\".\"driverid\" = \"R1\".\"driverid\"", sql)   # innermost → middle
    @test occursin("WHERE \"R1\".\"driverid\" = \"Tb\".\"driverid\"", sql)   # middle → outer
    @test !occursin("\"R2\".\"driverid\" = \"Tb\"", sql)                     # no level skipped
end

# ─────────────────────────────────────────────────────────────────────────────
# Subquery (#92) - render-isolation: rendering a query holding a Subquery must
# not corrupt the wrapped handler (query() runs on an internal deepcopy), so
# the same Subquery object renders identically across repeated inspections and
# across two different outer queries.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#92) - repeated renders are stable (internal deepcopy)" begin
    standings = M.Driver_standings.objects
    standings.filter("driverid" => OuterRef("driverid"), "position" => 1)
    standings.values("t" => Count("driverstandingsid"))
    shared = Subquery(standings)

    q1 = M.Driver.objects
    q1.values("surname", "n" => shared)
    first_sql = (q1 |> inspect_query)[:sql_text]
    first_params = (q1 |> inspect_query)[:parameters]

    # Same outer query re-rendered: identical SQL and parameters (no accumulated state).
    @test (q1 |> inspect_query)[:sql_text] == first_sql
    @test (q1 |> inspect_query)[:parameters] == first_params

    # A different outer query reusing the SAME Subquery object still renders the
    # correlation correctly and keeps its own parameter list uncorrupted.
    q2 = M.Driver.objects
    q2.filter("nationality" => "Brazilian")
    q2.values("surname", "n" => shared)
    insp2 = q2 |> inspect_query
    @test contains(insp2[:sql_text], "\"R1\".\"driverid\" = \"Tb\".\"driverid\"")
    @test insp2[:parameters] == [1, "Brazilian"]   # :select (inner) before :where (outer)
end

# ─────────────────────────────────────────────────────────────────────────────
# Subquery (#92) - order_by on a projected subquery alias: ORDER BY must
# reference the quoted ALIAS, not re-render the subquery. A re-render would
# duplicate the inner bind parameter into the ORDER BY clause — which has no
# parameter bucket — silently misaligning every SQLite placeholder after it.
# The exact parameter list proves the subquery rendered exactly once.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subquery projection (#92) - order_by on subquery alias renders alias only" begin
    p1_standings = M.Driver_standings.objects
    p1_standings.filter("driverid" => OuterRef("driverid"), "position" => 1)
    p1_standings.values("t" => Count("driverstandingsid"))

    q = M.Driver.objects
    q.filter("driverid__@lte" => 5)
    q.values("driverid", "n" => Subquery(p1_standings))
    q.order_by("-n")

    insp = q |> inspect_query
    sql = insp[:sql_text]

    @test contains(sql, "ORDER BY \"n\" DESC")      # alias reference…
    @test length(collect(eachmatch(r"\(SELECT", sql))) == 1  # …not a second rendered subquery
    @test insp[:parameters] == [1, 5]               # inner param once, outer param once
    @test count(==('?'), sql) == 2                  # marker count matches — no orphan placeholder
end

# ─────────────────────────────────────────────────────────────────────────────
# cjoin ON filters at two join depths bind in EMISSION order (#421)
# `build_row_join_sql_text` resolves every ON condition in Phase 1 (binding as it goes), then
# Phase 1b relocates a forward-referencing fragment onto the join it actually names — changing the
# order the fragments are EMITTED in. The `:join` bucket had already been filled in binding order,
# and nothing reconciled the two, so the first `?` took the relocated fragment's value.
#
# PostgreSQL was immune because `$N` numbering travels with the text; this file exists for exactly
# the class of defect that only a positional backend can have. The two values are deliberately of
# DIFFERENT TYPES — an Int year and a String country — so a swap is visible in the bucket rather
# than hiding behind two interchangeable strings. On a live SQLite a swap does not even error
# (SQLite is dynamically typed); it just returns nothing, which is why this shipped unnoticed.
#
# #973 refused the key that relocated (a cjoin filter reaching past its hop), so the deeper predicate
# is now written on its own hop with `on()` and binds where its join is emitted; the deep-first
# declaration is kept as the original bug's order. Rendering coverage for the same defect, on mock models and both backends, is in
# `test/unit/test_order_by_joins.jl`; execution coverage is in `test/integration/test_cjoin.jl`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Alignment Verification - cjoin ON filters across two join depths (#421)" begin
    # #973: the original shape — `circuitid__country` inside the race cjoin's filters — reaches past
    # the hop and is refused; the deeper predicate is written on its own hop instead.
    @test_throws FilterError M.Result.objects.cjoin("raceid" => "Race",
        filters = ["circuitid__country" => "Italy", "year" => 2009], warn = false)

    q = M.Result.objects
    q.values("points")
    # The circuit predicate is declared FIRST — the original bug's order. Reversed (the control
    # below), this same pair must render and bind identically.
    q.on("raceid__circuitid", "country" => "Italy")
    q.cjoin("raceid" => "Race", filters = ["year" => 2009], warn = false)

    insp = q |> inspect_query
    sql = insp[:sql_text]

    # Emission order: race's ON carries `year`, circuit's carries `country`, in that order.
    @test occursin("\"Tb_1\".\"year\" = ?", sql)
    @test occursin("\"Tb_2\".\"country\" = ?", sql)
    @test first(findfirst("\"Tb_1\".\"year\" = ?", sql)) < first(findfirst("\"Tb_2\".\"country\" = ?", sql))

    # ...so the bucket must read [year, country]. Pre-fix it was ["Italy", 2009]: the year marker
    # bound "Italy" and the country marker bound 2009.
    @test insp[:parameter_buckets][:join] == [2009, "Italy"]
    @test count(==('?'), sql) == 2
    @test insp[:parameter_buckets][:where] == []   # ON predicates stay in :join, never leak to WHERE

    # Control: the same two predicates declared the other way round — identical text and bucket.
    rev = M.Result.objects
    rev.values("points")
    rev.cjoin("raceid" => "Race", filters = ["year" => 2009], warn = false)
    rev.on("raceid__circuitid", "country" => "Italy")
    rev_insp = rev |> inspect_query
    @test rev_insp[:parameter_buckets][:join] == [2009, "Italy"]
    @test rev_insp[:sql_text] == sql
end

# ─────────────────────────────────────────────────────────────────────────────
# ORDER BY has its own bucket (#587).
#
# An ordering expression that BINDS — the `@yyyy_q` / `@yyyy_quad` labels expand to a CONCAT/CASE
# with nine operands — used to render under `:join`, which flattens BEFORE `:where` while the
# ORDER BY text prints AFTER it. Every other value in the statement shifted by nine positions, the
# counts still agreed, and SQLite returned the wrong rows without an error. PostgreSQL numbers `$N`
# at render, so it was always right — which is why each shape below is asserted against PostgreSQL's
# own `$N` walk (the cross-backend differential from the QueryBuilder skill) rather than a
# hand-written expectation. The four shapes are the four ways the missing bucket surfaced:
#
#   1. the base case — WHERE value bound last, printed first;
#   2. an aggregate ordering by an unprojected expression — `get_order_query` copies the term into
#      GROUP BY verbatim, so the text carries the nine `?` TWICE and only nine values were bound;
#   3. the projection memo — a label projected under another name and then ordered by path reused
#      the memoized text (nine `?`) and bound NOTHING for it;
#   4. a nested render — an `__@in` subquery ordering by a label filed its ORDER BY values in a
#      bucket `detach_nested_run!` sorted ahead of the subquery's own WHERE.
#
# Each also asserts `assert_marker_count` on both engines — #441's half — because shapes 2 and 3
# broke the COUNT, not the order, and an order-only assertion would have passed them.
# ─────────────────────────────────────────────────────────────────────────────
include("helper_marker_alignment.jl")
struct MockPostgresAlign <: PormG.PormGPostgres end
const _ALIGN_PG = MockPostgresAlign()

# `_pg_text_order` — PostgreSQL's vector read back in text order, the oracle below — lives in
# helper_marker_alignment.jl, shared with test_parameter_alignment_nested.jl (#936).

# Render on both engines, assert the count on each and the SQLite vector against the PG walk.
function _assert_order_by_aligned(build)
    sl = inspect_query(build())
    pg = inspect_query(build(); connection = _ALIGN_PG)
    assert_marker_count(sl, :sqlite)
    assert_marker_count(pg, :postgres)
    assert_bound_in_text_order(sl, _pg_text_order(pg))
    return sl
end

@testset "ORDER BY binds under its own bucket, in text position (#587)" begin
    # The nine operands the label binds, in the order they print.
    label_ops = Any["-Q", 3, 1, 6, 2, 9, 3, 12, 4]

    # Shape 1 — base: WHERE first, then the ordering operands. Before #587 the SQLite vector was
    # `["-Q", 3, …, 4, "x"]`: the predicate compared `name = '-Q'` and the label's separator was "x".
    sl = _assert_order_by_aligned() do
        q = M.Race.objects
        q.values("name")
        q.filter("name" => "Monza")
        q.order_by("date__@yyyy_q")
        q
    end
    @test sl[:parameters] == vcat(Any["Monza"], label_ops)
    @test sl[:parameter_buckets][:where] == ["Monza"]
    @test sl[:parameter_buckets][:order] == label_ops
    @test sl[:parameter_buckets][:group] == []      # not an aggregate: no GROUP BY is printed
    @test sl[:parameter_buckets][:join] == []       # the bucket it used to land in

    # No WHERE value at all — the ordering operands are the whole vector, and DESC changes only the
    # text. Both were correct before #587 (nothing to misorder against) and must stay so.
    for spelling in ("date__@yyyy_q", "-date__@yyyy_q")
        sl = _assert_order_by_aligned() do
            q = M.Race.objects
            q.values("name")
            q.order_by(spelling)
            q
        end
        @test sl[:parameters] == label_ops
    end

    # LIMIT / OFFSET bind under `:limit` (#46), which flattens after `:order` — their text is last.
    sl = _assert_order_by_aligned() do
        q = M.Race.objects
        q.values("name")
        q.filter("name" => "Monza")
        q.order_by("date__@yyyy_q")
        q.limit(5)
        q.offset(2)
        q
    end
    @test sl[:parameters] == vcat(Any["Monza"], label_ops, Any[5, 2])
    @test sl[:parameter_buckets][:limit] == [5, 2]

    # Shape 2 — aggregate ordering by an unprojected expression. The term is pushed into GROUP BY
    # as well, so the text prints the nine `?` twice: once under GROUP BY (before HAVING) and once
    # under ORDER BY (last). Before #587: 19 markers, 10 values, SQLite refused the statement.
    sl = _assert_order_by_aligned() do
        q = M.Race.objects
        q.values("c" => Count("raceid"))
        q.filter("name" => "Monza")
        q.order_by("date__@yyyy_q")
        q
    end
    @test sl[:parameters] == vcat(Any["Monza"], label_ops, label_ops)
    @test sl[:parameter_buckets][:group] == label_ops
    @test sl[:parameter_buckets][:order] == label_ops
    @test count("GROUP BY", sl[:sql_text]) == 1

    # …and with a HAVING value between the two copies: WHERE-less, so the vector is GROUP BY's copy,
    # the HAVING value, ORDER BY's copy.
    sl = _assert_order_by_aligned() do
        q = M.Race.objects
        q.values("name", "c" => Count("raceid"))
        q.filter("c__@gt" => 1)
        q.order_by("date__@yyyy_q")
        q
    end
    @test sl[:parameters] == vcat(label_ops, Any[1], label_ops)
    @test sl[:parameter_buckets][:having] == [1]

    # Shape 3 — the projection memo. The label is projected under ANOTHER name, so the same-name
    # alias branch did not fire; the term reused the memoized text and bound nothing for its nine
    # `?`. Now it orders by the projection's output name, like the same-name case: SELECT's nine
    # and the WHERE value are the whole vector, on both engines, and the text is `ORDER BY "q"`.
    # (Rendering it afresh instead would bind the operands twice and, on PostgreSQL, renumber the
    # `$N`s so the term stops matching the projection — a DISTINCT query then fails the #76 guard.)
    sl = _assert_order_by_aligned() do
        q = M.Race.objects
        q.values("q" => "date__@yyyy_q")
        q.filter("name" => "Monza")
        q.order_by("date__@yyyy_q")
        q
    end
    @test sl[:parameters] == vcat(label_ops, Any["Monza"])
    @test sl[:parameter_buckets][:select] == label_ops
    @test sl[:parameter_buckets][:order] == []
    @test occursin("ORDER BY \"q\"", sl[:sql_text])
    pg3 = inspect_query((q = M.Race.objects; q.values("q" => "date__@yyyy_q");
                         q.filter("name" => "Monza"); q.order_by("date__@yyyy_q"); q);
                        connection = _ALIGN_PG)
    @test occursin("ORDER BY \"q\"", pg3[:sql_text])

    # DISTINCT + the same shape builds on BOTH engines: the alias is in the projection by
    # construction, so the #76 guard is satisfied and nothing binds twice.
    sl = _assert_order_by_aligned() do
        q = M.Race.objects
        q.values("q" => "date__@yyyy_q")
        q.distinct()
        q.filter("name" => "Monza")
        q.order_by("date__@yyyy_q")
        q
    end
    @test sl[:parameters] == vcat(label_ops, Any["Monza"])
    @test occursin("DISTINCT", sl[:sql_text])

    # A memo hit that is NOT a projection — the label was rendered by a FILTER — has no alias to
    # order by, so the term renders fresh under `:order`: WHERE's nine and its value, then ORDER
    # BY's nine. (Asserted in full in the #586 testset below, once that fix is in.)

    # Control for shape 3 — projected under the SAME name, ORDER BY names the alias and binds
    # nothing: SELECT's nine and the WHERE value only. Unchanged by #587.
    sl = _assert_order_by_aligned() do
        q = M.Race.objects
        q.values("date__@yyyy_q")
        q.filter("name" => "Monza")
        q.order_by("date__@yyyy_q")
        q
    end
    @test sl[:parameters] == vcat(label_ops, Any["Monza"])
    @test sl[:parameter_buckets][:order] == []
    @test occursin("ORDER BY \"date__yyyy_q\"", sl[:sql_text])

    # Control — a memoized String path (a plain column ordered by name) still reuses the memo and
    # binds nothing; the bucket exists but stays empty.
    sl = _assert_order_by_aligned() do
        q = M.Race.objects
        q.values("n" => "name")
        q.filter("year" => 1991)
        q.order_by("name")
        q
    end
    @test sl[:parameters] == [1991]
    @test sl[:parameter_buckets][:order] == []

    # Shape 4 — nested. The subquery's own ORDER BY values are filed under `:order` inside the
    # nested run, and `detach_nested_run!` lifts the run in `_BUCKET_ORDER` — so the inner WHERE
    # value now precedes them, as it does in the text. Before #587 they sat in `:join` and were
    # lifted AHEAD of the inner WHERE value.
    sl = _assert_order_by_aligned() do
        inner = M.Race.objects
        inner.values("raceid")
        inner.filter("name" => "Monza")
        inner.order_by("date__@yyyy_q")
        q = M.Result.objects
        q.values("points")
        q.filter("points" => 10)
        q.filter("raceid__@in" => inner)
        q
    end
    @test sl[:parameters] == vcat(Any[10, "Monza"], label_ops)
    # The whole nested run re-emits into the parent's active bucket (`:where`), as one run.
    @test sl[:parameter_buckets][:where] == vcat(Any[10, "Monza"], label_ops)
    @test sl[:parameter_buckets][:order] == []
end

# ─────────────────────────────────────────────────────────────────────────────
# A composite transform in a predicate binds its operands ONCE (#586).
#
# `_get_filter_query(::SQLTypeOper)` rendered the left-hand side at its top and then, in the
# fallback ladder, rendered it AGAIN through `_get_select_query` — string discarded, parameters
# kept. A plain column binds nothing, which is how this survived; the `@yyyy_q` / `@yyyy_quad`
# labels bind nine operands, so a predicate on one carried nineteen values for ten markers. SQLite
# refused the statement; PostgreSQL's `$n` sequence had a gap where the discarded copy was numbered.
# Every shape below runs the cross-backend differential — the count on both engines, the SQLite
# vector against PostgreSQL's `$n` walk — and the PostgreSQL side additionally asserts the `$n`
# sequence is contiguous, which is the engine-specific criterion the count alone cannot see.
# ─────────────────────────────────────────────────────────────────────────────
function _assert_predicate_binds_once(build)
    sl = _assert_order_by_aligned(build)
    pg = inspect_query(build(); connection = _ALIGN_PG)
    refs = sort(unique(parse(Int, m.match[2:end]) for m in eachmatch(r"\$\d+", pg[:sql_text])))
    @test refs == collect(1:length(pg[:parameters]))
    return sl
end

# ─────────────────────────────────────────────────────────────────────────────
# LIMIT / OFFSET bind under `:limit` (#46)
#
# `:limit` is last in `_BUCKET_ORDER`, so a top-level LIMIT flattens after every other clause — the
# #587 testset above covers that. The shapes that can go wrong are the NESTED ones: an inner query's
# LIMIT binds into the same collector's `:limit` bucket while its text sits inside the parent's
# SELECT, WHERE or WITH. Only the nested-run lift (`detach_nested_run!`) moves it into the parent's
# run; without it the inner value would flatten at the statement's tail, after the parent's own
# values, with the count still right. Each shape is checked against PostgreSQL's `$N` walk (the
# differential) and against the vector spelled out, so a defect shared by both engines still fails.
# ─────────────────────────────────────────────────────────────────────────────
@testset "LIMIT / OFFSET bind in text position, nested renders included (#46)" begin
    # A projected scalar Subquery carrying its own LIMIT, under an outer WHERE + LIMIT/OFFSET.
    sl = _assert_order_by_aligned() do
        inner = M.Driver_standings.objects
        inner.filter("driverid" => OuterRef("driverid"), "position__@lte" => 3)
        inner.values("position")
        inner.order_by("-driverstandingsid")
        inner.limit(1)
        q = M.Driver.objects
        q.values("surname", "best" => Subquery(inner))
        q.filter("nationality" => "Brazilian")
        q.limit(10)
        q.offset(20)
        q
    end
    @test sl[:parameters] == Any[3, 1, "Brazilian", 10, 20]
    @test sl[:parameter_buckets][:select] == [3, 1]   # the inner LIMIT rides inside SELECT's run
    @test sl[:parameter_buckets][:limit] == [10, 20]

    # An `__@in` subquery with a LIMIT, between two outer WHERE values.
    sl = _assert_order_by_aligned() do
        inner = M.Result.objects.filter("positionorder" => 1).values("driverid").limit(5)
        q = M.Driver.objects
        q.values("surname")
        q.filter("nationality" => "Brazilian")
        q.filter("driverid__@in" => inner)
        q.filter("surname__@startswith" => "S")
        q.limit(3)
        q
    end
    @test sl[:parameters] == Any["Brazilian", 1, 5, "S%", 3]
    @test sl[:parameter_buckets][:where] == Any["Brazilian", 1, 5, "S%"]

    # A CTE body with a LIMIT: its values belong to the WITH clause, ahead of the main WHERE.
    sl = _assert_order_by_aligned() do
        races = M.Race.objects.filter("year" => 1991).values("raceid")
        races.order_by("raceid")
        races.limit(4)
        q = M.Result.objects.filter("positionorder" => 1)
        q.values("resultid")
        _with(q, "r91", races, join_field = "raceid" => "raceid")
        q.limit(2)
        q
    end
    @test sl[:parameters] == Any[1991, 4, 1, 2]
    @test sl[:parameter_buckets][:cte] == [1991, 4]
end

@testset "offset() alone renders on both engines (#46)" begin
    # SQLite's grammar has no standalone OFFSET (`LIMIT expr [OFFSET expr]`), so before #46 an
    # offset-only query was a syntax error there. It now renders SQLite's no-limit spelling, a
    # constant `-1`; PostgreSQL keeps the bare OFFSET.
    build() = (q = M.Driver.objects; q.values("surname"); q.filter("nationality" => "German"); q.offset(7); q)
    sl = inspect_query(build())
    pg = inspect_query(build(); connection = _ALIGN_PG)
    assert_marker_count(sl, :sqlite)
    assert_marker_count(pg, :postgres)
    @test occursin("LIMIT -1 \nOFFSET ?", sl[:sql_text])
    @test sl[:parameters] == Any["German", 7]
    @test occursin("OFFSET \$2", pg[:sql_text])
    @test !occursin("LIMIT", pg[:sql_text])
    @test pg[:parameters] == Any["German", 7]

    # exists() keeps its own constant `LIMIT 1` and binds only the caller's OFFSET.
    ex = (q = build(); q.exists(show_query = :dict))
    @test occursin(r"LIMIT 1\s+OFFSET \?", ex[:sql_text])
    @test ex[:parameters] == Any["German", 7]
end

@testset "a composite transform in a predicate binds once (#586)" begin
    q_ops    = Any["-Q", 3, 1, 6, 2, 9, 3, 12, 4]   # @yyyy_q: four WHEN arms
    quad_ops = Any["-Q", 4, 1, 8, 2, 12, 3]         # @yyyy_quad: three

    # Scalar comparison, base model — operands then the comparison value, nothing else.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("name")
        q.filter("date__@yyyy_q" => "1991-Q1")
        q
    end
    @test sl[:parameters] == vcat(q_ops, Any["1991-Q1"])
    @test sl[:parameter_buckets][:where] == vcat(q_ops, Any["1991-Q1"])

    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("name")
        q.filter("date__@yyyy_quad" => "1991-Q1")
        q
    end
    @test sl[:parameters] == vcat(quad_ops, Any["1991-Q1"])

    # Membership: the list expands after the operands.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("name")
        q.filter("date__@yyyy_q__@in" => ["1991-Q1", "1992-Q2"])
        q
    end
    @test sl[:parameters] == vcat(q_ops, Any["1991-Q1", "1992-Q2"])

    # A neighbouring WHERE value on each side, so a displaced operand would be visible.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("name")
        q.filter("year" => 1991)
        q.filter("date__@yyyy_q" => "1991-Q1")
        q.filter("name" => "Monza")
        q
    end
    @test sl[:parameters] == vcat(Any[1991], q_ops, Any["1991-Q1", "Monza"])

    # A joined path: the label over a ForeignKey's column.
    sl = _assert_predicate_binds_once() do
        q = M.Result.objects
        q.values("points")
        q.filter("raceid__date__@yyyy_q" => "1991-Q1")
        q
    end
    @test sl[:parameters] == vcat(q_ops, Any["1991-Q1"])
    @test occursin("JOIN", sl[:sql_text])

    # Inside an `__@in` subquery and an Exists — nested renders lift the run as one, in text order.
    sl = _assert_predicate_binds_once() do
        inner = M.Race.objects
        inner.values("raceid")
        inner.filter("date__@yyyy_q" => "1991-Q1")
        q = M.Result.objects
        q.values("points")
        q.filter("points" => 10)
        q.filter("raceid__@in" => inner)
        q
    end
    @test sl[:parameters] == vcat(Any[10], q_ops, Any["1991-Q1"])

    sl = _assert_predicate_binds_once() do
        inner = M.Race.objects
        inner.filter("raceid" => OuterRef("raceid"))
        inner.filter("date__@yyyy_q" => "1991-Q1")
        q = M.Result.objects
        q.values("points")
        q.filter("points" => 10)
        q.filter(Exists(inner))
        q
    end
    @test sl[:parameters] == vcat(Any[10], q_ops, Any["1991-Q1"])

    # Inside a CTE body: the label predicate binds under `:cte`, once.
    sl = _assert_predicate_binds_once() do
        body = M.Race.objects
        body.values("raceid", "name")
        body.filter("date__@yyyy_q" => "1991-Q1")
        q = M.Result.objects
        q.values("points", "r91__name")
        _with(q, "r91", body, join_field = "raceid" => "raceid")
        q.filter("points" => 10)
        q
    end
    @test sl[:parameters] == vcat(q_ops, Any["1991-Q1", 10])
    @test sl[:parameter_buckets][:cte] == vcat(q_ops, Any["1991-Q1"])

    # Filter AND order on the same label — the #587 memo rule and the #586 single render together:
    # WHERE's nine and its value, then ORDER BY's fresh nine.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("name")
        q.filter("date__@yyyy_q" => "1991-Q1")
        q.order_by("date__@yyyy_q")
        q
    end
    @test sl[:parameters] == vcat(q_ops, Any["1991-Q1"], q_ops)

    # Projected AND filtered — the projection memoizes the label's text, and the filter path used
    # to reuse it: nine `?` in WHERE with nothing bound for them, masked only by the discarded
    # second render binding nine values under the right bucket by accident. WHERE renders fresh:
    # SELECT's nine, WHERE's nine and its value.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("name", "q" => "date__@yyyy_q")
        q.filter("date__@yyyy_q" => "1991-Q1")
        q
    end
    @test sl[:parameters] == vcat(q_ops, q_ops, Any["1991-Q1"])
    @test sl[:parameter_buckets][:select] == q_ops
    @test sl[:parameter_buckets][:where] == vcat(q_ops, Any["1991-Q1"])

    # …and all three positions at once, the documented example: SELECT, WHERE, ORDER BY. The
    # ORDER BY term is projected under `q`, so it orders by that alias (#587) and binds nothing.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("name", "q" => "date__@yyyy_q")
        q.filter("date__@yyyy_q" => "1991-Q1")
        q.order_by("-date__@yyyy_q")
        q
    end
    @test sl[:parameters] == vcat(q_ops, q_ops, Any["1991-Q1"])
    @test occursin("ORDER BY \"q\" DESC", sl[:sql_text])

    # A projected plain column filtered by path still reuses the memo — nothing to bind, and the
    # selector is the one the projection resolved.
    sl = _assert_predicate_binds_once() do
        q = M.Result.objects
        q.values("points", "d" => "raceid__date")
        q.filter("raceid__date" => "1991-03-10")
        q
    end
    @test sl[:parameters] == ["1991-03-10"]

    # The number transform is the control: one function call, one value. Unchanged.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("name")
        q.filter("date__@quarter" => 1)
        q
    end
    @test sl[:parameters] == [1]

    # `BETWEEN` on a transform column renders the left-hand side once as well — an arm that used
    # to re-render it. (`ISNULL` binds nothing, so it has no binding shape — #972 lets it follow a
    # transform, as `IS [NOT] NULL` on the transform's text.)
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("name")
        q.filter("date__@yyyy_q__@range" => ["1991-Q1", "1991-Q4"])
        q
    end
    @test sl[:parameters] == vcat(q_ops, Any["1991-Q1", "1991-Q4"])
    @test occursin("BETWEEN", sl[:sql_text])
end

# ─────────────────────────────────────────────────────────────────────────────
# A pattern lookup on a projection alias renders through Dialect, and binds decorated (#618).
#
# The HAVING/projection-alias branch in `get_filter_query` was a hand-rolled duplicate of the WHERE
# predicate render, and it was missing both halves of the pattern path: it printed
# `"$(field) $(operator) $(placeholder)"` for anything that was not `IN`/`NOT IN`, so the LOOKUP NAME
# reached the server as a SQL token — `HAVING MAX("Tb"."name") istartswith $1` — and it called
# `add_parameter!` with no `contains=`/`operator=`, so the value was bound with no `%` and, worse, no
# `escape_like_pattern`. The two halves are coupled: the keyword and the `ESCAPE` clause come from the
# Dialect arm, the `%` and the backslash-escaping from the binding flags, and either alone is wrong.
#
# The fix routes both clauses through one `_render_predicate` ladder, so the assertions below are
# written as WHERE-vs-HAVING equivalences wherever the two can be compared: a divergence is the
# defect, and an equivalence cannot be satisfied by re-inlining a second ladder that happens to agree
# today. The registry sweep is the other half — it walks `PATTERN_LOOKUP_OPERATORS` rather than a
# hand-listed few, because #604 showed this family grows and a hand-list is how a member gets missed.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a pattern lookup on a projection alias renders through Dialect (#618)" begin
    # `Max("name")` over a CharField: `_having_alias_formatter` resolves `format_text_sql`, so the
    # term passes the value guard and reaches the render — which is what made this reachable.
    alias_q() = (q = M.Race.objects; q.values("nm" => Max("name"));
                 q.filter("nm__@istartswith" => "Mon"); q)
    # The same lookup on the same physical column, in WHERE. This is the oracle: HAVING must apply
    # the identical operator rendering and the identical value decoration.
    where_q() = (q = M.Race.objects; q.values("name");
                 q.filter("name__@istartswith" => "Mon"); q)

    sl_alias = _assert_order_by_aligned(alias_q)          # cross-backend differential + marker count
    pg_alias = inspect_query(alias_q(); connection = _ALIGN_PG)
    sl_where = inspect_query(where_q())
    pg_where = inspect_query(where_q(); connection = _ALIGN_PG)

    # The render half. Before #618 the HAVING text was `MAX("Tb"."name") istartswith $1` — the
    # PormGsuffix key printed as SQL, which neither engine parses.
    @test occursin("ILIKE", pg_alias[:sql_text])
    @test occursin("ESCAPE", pg_alias[:sql_text])
    @test !occursin("istartswith", pg_alias[:sql_text])
    @test !occursin("istartswith", sl_alias[:sql_text])
    # SQLite folds case with the registered `pormg_lower` UDF (#78) rather than ILIKE; whatever the
    # dialect does for a column it must do for an aggregate, so compare the shapes directly.
    @test occursin("pormg_lower", sl_alias[:sql_text]) == occursin("pormg_lower", sl_where[:sql_text])
    @test occursin("ESCAPE", sl_alias[:sql_text]) == occursin("ESCAPE", sl_where[:sql_text])

    # The bind half, and the reason the two halves cannot be split: the Dialect arm emits `ESCAPE`,
    # but only `contains=` puts a `%` on the value. Before #618 this bound "Mon".
    @test sl_alias[:parameters] == ["Mon%"]
    @test pg_alias[:parameters] == ["Mon%"]
    @test sl_alias[:parameters] == sl_where[:parameters]      # WHERE is the oracle
    @test pg_alias[:parameters] == pg_where[:parameters]
    # It lands in `:having`, not `:where` — the clause context the branch already set is preserved.
    @test sl_alias[:parameter_buckets][:having] == ["Mon%"]
    @test sl_alias[:parameter_buckets][:where] == []

    # `escape_like_pattern` is the half a missing `contains=` silently drops, and it is the one with a
    # security shape: a `%` or `_` the CALLER typed is data, not a wildcard. `"50%_x"` must bind with
    # both metacharacters escaped and exactly one trailing wildcard added.
    esc_q() = (q = M.Race.objects; q.values("nm" => Max("name"));
               q.filter("nm__@istartswith" => "50%_x"); q)
    sl_esc = inspect_query(esc_q())
    @test sl_esc[:parameters] == ["50\\%\\_x%"]
    @test inspect_query(esc_q(); connection = _ALIGN_PG)[:parameters] == ["50\\%\\_x%"]

    # …and a contains/suffix operator decorates on the other side, so the shape is the operator's,
    # not a blanket append. `_apply_like_wildcards` picks it from the three LIKE_* tuples.
    con_q() = (q = M.Race.objects; q.values("nm" => Max("name"));
               q.filter("nm__@icontains" => "onz"); q)
    @test inspect_query(con_q())[:parameters] == ["%onz%"]
    end_q() = (q = M.Race.objects; q.values("nm" => Max("name"));
               q.filter("nm__@iendswith" => "za"); q)
    @test inspect_query(end_q())[:parameters] == ["%za"]

    # ── The registry sweep ────────────────────────────────────────────────────────
    # Every PATTERN_LOOKUP_OPERATORS name, not a hand-picked three. Two properties per name, both of
    # which the old bare-infix render violated for ALL of them: the lookup name never appears as SQL,
    # and the rendered HAVING predicate is byte-identical to what the same Dialect arm produces for
    # the same left-hand side. The second is what makes this a real assertion rather than a smoke
    # test — it pins the alias path to `Dialect`, not merely to "not the operator name".
    # The oracle is asked of `Dialect` per engine rather than derived from a hardcoded list of
    # PG-only names: four of these (`*unaccent*`) refuse on SQLite and two of those four are also
    # `LIKE_WILDCARD_OPERATORS` members, so any split written here by hand is a second declaration
    # that can drift from `Dialect`. Asking the arm directly cannot.
    _LHS = "MAX(\"Tb\".\"name\")"
    for op in PormG.PATTERN_LOOKUP_OPERATORS
        build() = (q = M.Race.objects; q.values("nm" => Max("name"));
                   q.filter("nm__@$(op)" => "Mon"); q)
        for (conn, ph) in ((_ALIGN_PG, "\$1"), (MockSQLite(), "?"))
            # What the Dialect arm itself produces for this left-hand side, or the capability error
            # it raises. The alias path must reproduce it exactly.
            oracle = try
                getfield(PormG.Dialect, Symbol(op))(conn, _LHS, ph)
            catch e
                e
            end
            if oracle isa Exception
                # PostgreSQL-only lookup: HAVING must report the capability error, as WHERE does.
                # Before #618 it rendered `HAVING MAX(...) iunaccent_exact ?` and failed at the
                # server instead — a PormG operator name surfacing as a SQL syntax error.
                @test_throws typeof(oracle) inspect_query(build(); connection = conn)
            else
                d = inspect_query(build(); connection = conn)
                @test strip(split(d[:sql_text], "HAVING")[end]) == strip(oracle)
                @test !occursin(op, d[:sql_text])     # the lookup name never reaches the SQL
            end
        end
    end

    # ── Controls: what the shared ladder must NOT have changed ────────────────────
    # Comparison on an alias — the ordinary HAVING spelling the docs show.
    cmp_q() = (q = M.Race.objects; q.values("n" => Count("raceid")); q.filter("n__@gt" => 5); q)
    sl_cmp = _assert_order_by_aligned(cmp_q)
    @test occursin("COUNT(\"Tb\".\"raceid\") > ?", sl_cmp[:sql_text])
    @test sl_cmp[:parameters] == [5]

    # Membership on an alias — #411's fix lived in the branch this commit deleted, so it has to be
    # re-proved through the shared ladder: parenthesised on SQLite, `= ANY(...)` on PostgreSQL.
    in_q() = (q = M.Race.objects; q.values("nm" => Max("name"));
              q.filter("nm__@in" => ["Monza", "Imola"]); q)
    sl_in = inspect_query(in_q())
    pg_in = inspect_query(in_q(); connection = _ALIGN_PG)
    @test occursin("IN (?, ?)", sl_in[:sql_text])
    @test occursin("= ANY(\$1)", pg_in[:sql_text])
    nin_q() = (q = M.Race.objects; q.values("nm" => Max("name"));
               q.filter("nm__@nin" => ["Monza"]); q)
    @test occursin("<> ALL(\$1)", inspect_query(nin_q(); connection = _ALIGN_PG)[:sql_text])

    # A pattern lookup over a TRANSFORM column shares the bind half (its render half was already
    # right — it reaches the same Dialect dispatch). `@yyyy_mm` is a `ToChar` carrying
    # `format_yyyy_mm`, so the value must satisfy `^\d{4}-\d{2}$`: the issue's own literal example
    # ("199") never reaches the binding at all, the formatter rejects it first.
    tr_q() = (q = M.Race.objects; q.values("name");
              q.filter("date__@yyyy_mm__@istartswith" => "1991-03"); q)
    sl_tr = inspect_query(tr_q())
    @test sl_tr[:parameters] == ["1991-03%"]   # before #618: "1991-03", undecorated and unescaped
    @test !occursin("istartswith", sl_tr[:sql_text])

    # The JSONB four (and #28's array three) are refused on an alias, and the refusal must name the
    # LOOKUP THE USER TYPED.
    # They never reached `_render_predicate` (`_resolve_having_filter_value` refused first), so nothing
    # leaked — but the message blamed the VALUE's type ("the c projection alias is the type number.
    # Please check the value: {…}") for what is really "this lookup has no alias renderer". (#618 also
    # refused `@range` / `@nrange` / `@isnull` here; #654 supports them — see the next testset.)
    for (spelling, value) in (("jcontains", Dict("a" => 1)), ("has_key", "a"),
                              ("has_any_keys", ["a", "b"]), ("has_keys", ["a", "b"]),
                              # #28: the array three, for the same reason — no alias renderer.
                              ("acontains", [1]), ("contained_by", [1]), ("overlap", [1]))
        err = @test_throws PormG.FilterError (q = M.Race.objects;
                                             q.values("n2" => Count("raceid"));
                                             q.filter("n2__@$(spelling)" => value);
                                             inspect_query(q))
        @test occursin("@$(spelling)", err.value.msg)
        @test occursin("n2", err.value.msg)
        @test !occursin("is the type", err.value.msg)   # not a value-type complaint any more
    end

    # An operator no renderer knows is refused at build time. The alias branch had no `else` arm at
    # all, so anything at all reached the server as a bare token; the shared ladder brings WHERE's
    # refusal with it.
    bad = OperObject(operator = "totally_not_an_operator", values = "x",
                     column = SQLField("nm", "nm"))
    bad_q = M.Race.objects
    bad_q.values("nm" => Max("name"))
    push!(bad_q.object.filter, bad)
    @test_throws PormG.FilterError inspect_query(bad_q)
end

# ─────────────────────────────────────────────────────────────────────────────
# @range / @nrange / @isnull on a projection alias render through the one ladder (#654)
# #618 refused all three on an alias: their WHERE arms returned ABOVE `_render_predicate`, so the
# shared ladder never learned them. #654 moved them into it — `BETWEEN` takes a pair of placeholders,
# `ISNULL` takes its polarity — so `HAVING COUNT(x) BETWEEN $1 AND $2` is one spelling, not two
# predicates. `BETWEEN` is the first TWO-parameter operator to reach the `:having` bucket, which is
# why the proof is the cross-backend differential: PostgreSQL numbers `$n` as it binds, so its text
# order is authoritative, and SQLite's flat vector must equal it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "@range / @nrange / @isnull on a projection alias (#654)" begin
    # ── @range / @nrange: both operands bound, in :having, in text order ─────────
    for (spelling, keyword) in (("range", "BETWEEN"), ("nrange", "NOT BETWEEN"))
        rng_q() = (q = M.Race.objects; q.values("year", "n" => Count("raceid"));
                   q.filter("n__@$(spelling)" => [10, 16]); q)
        sl = _assert_order_by_aligned(rng_q)
        pg = inspect_query(rng_q(); connection = _ALIGN_PG)
        @test occursin("HAVING COUNT(\"Tb\".\"raceid\") $(keyword) ? AND ?", sl[:sql_text])
        @test occursin("HAVING COUNT(\"Tb\".\"raceid\") $(keyword) \$1 AND \$2", pg[:sql_text])
        @test sl[:parameters] == [10, 16]
        @test sl[:parameter_buckets][:having] == [10, 16]
        @test sl[:parameter_buckets][:where] == []
        # `range` must not be read as a prefix of `nrange`'s keyword: the plain lookup is BETWEEN only.
        spelling == "range" && @test !occursin("NOT BETWEEN", sl[:sql_text])
    end

    # ── Behind a projection that BINDS (#595's shape) ────────────────────────────
    # The HAVING left-hand side re-renders the CASE, which binds its own two operands into `:having`
    # AHEAD of the range's — `COUNT(CASE WHEN year = ? THEN ? END) BETWEEN ? AND ?`. A range bound
    # before its left-hand side, or once per pair instead of per operand, misaligns every marker.
    case_q() = (q = M.Race.objects;
                q.values("circuitid", "c" => Count(Case([When("year" => 1991, then = 1)])));
                q.filter("c__@range" => [1, 3]); q)
    sl_case = _assert_order_by_aligned(case_q)
    @test sl_case[:parameter_buckets][:having] == [1991, 1, 1, 3]
    @test occursin(r"HAVING COUNT\(CASE.*END\s*\) BETWEEN \? AND \?"s, sl_case[:sql_text])

    # ── Both operands format through the alias's type, in ONE guard (#467) ───────
    # A `Max` over a date column is typed as a date (#652), so each operand binds as its text form and
    # a wrong-typed pair refuses naming the alias — an InvalidValueError located on it since #971.
    date_q() = (q = M.Race.objects; q.values("year", "last" => Max("date"));
                q.filter("last__@range" => [Date("1991-01-01"), Date("1991-12-31")]); q)
    @test _assert_order_by_aligned(date_q)[:parameters] == ["1991-01-01", "1991-12-31"]
    bad_err = @test_throws PormG.InvalidValueError (q = M.Race.objects; q.values("year", "last" => Max("date"));
                                             q.filter("last__@range" => ["x", "y"]); inspect_query(q))
    @test occursin("filter on the `last` projection alias", bad_err.value.msg)

    # ── Arity survives: still enforced where the filter is parsed ────────────────
    # A PIN, not a regression test: the vector cases pass on the pre-#654 code too, because the
    # parse-time check fires before #618's refusal did. PR #651 regressed exactly this once and
    # rendered a silently truncated BETWEEN, which is why it is pinned for an alias now that one can
    # reach the range binder.
    for vals in ([1], [1, 2, 3])
        err = @test_throws PormG.FilterError (q = M.Race.objects; q.values("year", "n" => Count("raceid"));
                                             q.filter("n__@range" => vals); inspect_query(q))
        @test occursin("requires exactly 2 values, got $(length(vals))", err.value.msg)
    end
    # The SCALAR case is the real regression test. It was never checked: `"year__@range" => 5` died
    # as a raw `BoundsError` in WHERE, and the same error reached HAVING once the alias could bind a
    # range. Now the parse step refuses both in the vector arm's words.
    for key in ("n__@range", "year__@nrange")
        err = @test_throws PormG.FilterError (q = M.Race.objects; q.values("year", "n" => Count("raceid"));
                                             q.filter(key => 5); inspect_query(q))
        @test occursin("requires exactly 2 values, got 1", err.value.msg)
    end
    # A non-Bool `@isnull` is refused as a VALUE problem in the user's vocabulary — never as
    # "ISNULL is not a supported operator", which the move into the shared ladder would otherwise say.
    for key in ("n__@isnull", "name__@isnull")
        err = @test_throws PormG.FilterError (q = M.Race.objects; q.values("year", "n" => Max("round"));
                                             q.filter(key => "true"); inspect_query(q))
        @test occursin("takes true or false", err.value.msg)
        @test !occursin("ISNULL", err.value.msg)
    end

    # ── @isnull: per aggregate ───────────────────────────────────────────────────
    # MAX/MIN/SUM/AVG are NULL exactly when every value in the group is — a real question. The render
    # binds nothing, so both engines agree trivially; the assertion that matters is the SQL.
    for (agg, fname) in ((Max, "MAX"), (PormG.Functions.Min, "MIN"), (Sum, "SUM"), (Avg, "AVG"))
        for (polarity, suffix) in ((true, "IS NULL"), (false, "IS NOT NULL"))
            isn_q() = (q = M.Race.objects; q.values("year", "x" => agg("round"));
                       q.filter("x__@isnull" => polarity); q)
            sl_isn = _assert_order_by_aligned(isn_q)
            @test occursin("HAVING $(fname)(\"Tb\".\"round\") $(suffix)", sl_isn[:sql_text])
            @test sl_isn[:parameters] == []
        end
    end
    # COUNT never returns NULL, so the lookup could never match — refused rather than rendered as a
    # filter that is silently always-false. The message names the alias and says why.
    cnt_err = @test_throws PormG.FilterError (q = M.Race.objects; q.values("year", "n" => Count("raceid"));
                                             q.filter("n__@isnull" => true); inspect_query(q))
    @test occursin("COUNT never returns NULL", cnt_err.value.msg)
    @test occursin("n", cnt_err.value.msg)
    # A bare column alias takes `ISNULL`'s own rule, exactly as in WHERE: no call, so it renders.
    # #701: and it renders IN WHERE. A bare `F("name")` is a row value, and this query has no
    # aggregate and so no GROUP BY; the `HAVING` this line used to expect is the statement both
    # engines reject.
    f_q() = (q = M.Race.objects; q.values("year", "nm" => F("name")); q.filter("nm__@isnull" => false); q)
    f_sql = inspect_query(f_q())[:sql_text]
    @test occursin("WHERE \"Tb\".\"name\" IS NOT NULL", f_sql)
    @test !occursin("HAVING", f_sql)

    # ── The WHERE forms are unchanged by the move into the ladder ────────────────
    # Same lookups on real columns, asserted on SQL and bound vector — the refactor's regression test.
    w_rng = inspect_query((q = M.Race.objects; q.values("name"); q.filter("year__@range" => [1990, 1991]); q))
    @test occursin("WHERE \"Tb\".\"year\" BETWEEN ? AND ?", w_rng[:sql_text])
    @test w_rng[:parameters] == [1990, 1991]
    w_isn = inspect_query((q = M.Race.objects; q.values("name"); q.filter("name__@isnull" => true); q))
    @test occursin("WHERE \"Tb\".\"name\" IS NULL", w_isn[:sql_text])
    @test w_isn[:parameters] == []
end

# ─────────────────────────────────────────────────────────────────────────────
# A HAVING predicate on a projection that BINDS renders its own values (#595).
#
# The alias branch took `memo_projection(...).field` — the projection's already-rendered SQL text —
# and printed it under HAVING verbatim. When the projected expression binds, those placeholders'
# values were filed under `:select`, so the reprint emitted markers with nothing behind them. This is
# the third and last consumer of the memo to get the gate that #586 put on the WHERE path and #587 on
# ORDER BY: reuse the text only for node kinds that cannot bind, otherwise render afresh.
#
# The issue recorded this as latent, "not reachable through the public surface today". It is
# reachable: `Case`/`When` are exported, and `Count(Case([When(...)]))` filtered by its alias needs no
# more than the two lines below. `_having_alias_formatter` resolves COUNT to `format_number_sql`, so
# the value guard passes and the branch is entered with binding text. Measured before the fix:
# five markers, three bound values — SQLite cannot bind the statement.
#
# Note which engine catches it. PostgreSQL numbers `$n` AT RENDER, so reprinting the text reuses
# `$1`/`$2` and stays correct — `_assert_predicate_binds_once`'s contiguity check passes on the
# unpatched code. It is `assert_marker_count` on the SQLite side that fails, which is why every shape
# here goes through the differential rather than a PostgreSQL-only assertion.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a HAVING predicate on a binding projection renders its own values (#595)" begin
    case_ops = Any[1991, 1]      # the two operands `Case([When("year" => 1991, then = 1)])` binds

    # The reachable shape. Ungrouped: the aggregate is the only projection, so no GROUP BY prints
    # and the whole vector is SELECT's copy, HAVING's copy, then the comparison value.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("c" => Count(Case([When("year" => 1991, then = 1)])))
        q.filter("c__@gt" => 0)
        q
    end
    @test sl[:parameters] == vcat(case_ops, case_ops, Any[0])
    @test sl[:parameter_buckets][:select] == case_ops
    @test sl[:parameter_buckets][:having] == vcat(case_ops, Any[0])
    # The operands bind BEFORE the comparison value, because that is the order they print in.
    @test sl[:parameter_buckets][:having][end] == 0

    # Grouped: a GROUP BY column between the two copies. `:group` stays empty (the grouping term is
    # a plain column, which binds nothing), and the run still reads SELECT, HAVING, in text order.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("year", "c" => Count(Case([When("year" => 1991, then = 1)])))
        q.filter("c__@gt" => 0)
        q
    end
    @test sl[:parameters] == vcat(case_ops, case_ops, Any[0])
    @test sl[:parameter_buckets][:group] == []
    @test occursin("GROUP BY", sl[:sql_text])

    # A neighbouring WHERE value on the same query, so a displaced operand would be visible: WHERE
    # flattens before HAVING, and SELECT before both.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("year", "c" => Count(Case([When("year" => 1991, then = 1)])))
        q.filter("name" => "Monza")
        q.filter("c__@gt" => 0)
        q
    end
    @test sl[:parameters] == vcat(case_ops, Any["Monza"], case_ops, Any[0])
    @test sl[:parameter_buckets][:where] == ["Monza"]

    # Membership over the same binding alias — the operands precede the list, once per clause.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("c" => Count(Case([When("year" => 1991, then = 1)])))
        q.filter("c__@in" => [0, 1])
        q
    end
    @test sl[:parameters] == vcat(case_ops, case_ops, Any[0, 1])

    # ── Controls: the memo reuse that must NOT have changed ───────────────────────
    # A non-binding aggregate keeps reusing the memoized text — that is the common case and the
    # reason the gate is on node kind rather than "always render fresh". Nothing binds for the LHS,
    # so `:select` stays empty and `:having` holds only the comparison value.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("c" => Count("raceid"))
        q.filter("c__@gt" => 5)
        q
    end
    @test sl[:parameters] == [5]
    @test sl[:parameter_buckets][:select] == []
    @test sl[:parameter_buckets][:having] == [5]
    # …and the HAVING left-hand side is still the projection's own expression, not a re-derivation.
    @test occursin("HAVING COUNT(\"Tb\".\"raceid\") > ?", sl[:sql_text])

    # The `String`/CTE/Joined arm of the gate is DEFENSIVE, not decorative, and this is why: a plain
    # column projected under a new name memoizes under its PATH, not the alias, so filtering by the
    # alias never reaches the HAVING branch at all — it is refused as an unknown field, listing the
    # aliases that were actually declared (#446/#474). Asserted so that if a later change makes
    # alias-on-label reachable, the arm that keeps reusing the memo for it is already in place and
    # this test says what changed.
    alias_miss = @test_throws PormG.UnknownFieldError (q = M.Race.objects;
                                                       q.values("n" => "name");
                                                       q.filter("n" => "Monza");
                                                       inspect_query(q))
    # `_plain`: the alias list is colorized, so this needle spans "declared aliases: " +
    # "\e[4m\e[32mn\e[0m". Matches locally (non-TTY, `_emsg` strips) and fails on CI (colour on).
    # #1004: the list used to read the memo, which holds this projection under its PATH, so it
    # offered `name` — a field the message had just listed — and never `n`, the name the caller
    # declared. It reads the declaration now, and says how the projection is reached instead.
    @test occursin(r"declared aliases: n$"m, _plain(alias_miss.value.msg))   # `n`, not `name`
    @test occursin("Filter \"name\" instead", _plain(alias_miss.value.msg))

    # An aggregate over a joined path binds nothing either, so it reuses the memo and keeps the ONE
    # join it registered — a fresh render must not have produced a second one.
    sl = _assert_predicate_binds_once() do
        q = M.Result.objects
        q.values("driverid__surname", "n" => Count("resultid"))
        q.filter("n__@gte" => 1)
        q
    end
    @test sl[:parameters] == [1]
    @test count("JOIN", sl[:sql_text]) == 1

    # #618 and #595 in one query: a binding aggregate compared through the shared render ladder.
    # The operands bind under `:having` and the comparison value is decorated — both fixes, one shape.
    sl = _assert_predicate_binds_once() do
        q = M.Race.objects
        q.values("c" => Count(Case([When("year" => 1991, then = 1)])), "nm" => Max("name"))
        q.filter("c__@gt" => 0)
        q.filter("nm__@istartswith" => "Mon")
        q
    end
    @test sl[:parameters] == vcat(case_ops, case_ops, Any[0, "Mon%"])
end
