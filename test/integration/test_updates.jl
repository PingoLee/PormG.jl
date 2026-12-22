if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
# The bulk-update testsets seed through the shared bulk scratch helpers. runtests.jl includes them at
# top level, so load them only when this file runs on its own (#1783, as #1764 did for test_inserts.jl).
if !isdefined(Main, :_seed_bulk_update_scratch_parents!)
    include("common_bulk_scratch_setup.jl")
end
import Decimals   # #1279: the Decimal a DecimalField reads back as

@testset "Single and Bulk Insert/Update" begin
  query = M.Just_a_test_deletion.objects;
    query.exists() && query.delete(allow_delete_all = true);
  # Seed the table with a few rows so updates have targets
  query.create("name" => "test", "test_result" => 1, "test_result_set_default" => nothing)
  query.create("name" => "test", "test_result" => 2, "test_result_set_default" => nothing)
  query.create("name" => "test", "test_result" => 3, "test_result_set_default" => nothing)
  @test query.count() == 3

  # Update a single row and ensure the filtered row is the only one affected
  query.filter("test_result" => 1)
  query.update("name" => "test_update")
  query.filter("name" => "test_update")
  @test query.count() == 1

  # Bulk update every row by reloading the query and mutating a DataFrame copy
  query = M.Just_a_test_deletion.objects
  df = query |> DataFrame
  for (index, row) in enumerate(eachrow(df))
      row.name = "test_update_$(index)"
  end
  bulk_update(query, df, columns=["name"], match_on=["id"])
  query = M.Just_a_test_deletion.objects
  query.filter("name" => "test_update_1")
  @test query.count() == 1

  # Bulk update with an extra static filter to show the filter override behavior
  query = M.Just_a_test_deletion.objects
  df = query |> DataFrame
  for (index, row) in enumerate(eachrow(df))
      row.name = "test_bulk_update"
  end
  bulk_update(query, df, columns=["name"], match_on=["id"], filters=["test_result" => 1], show_query=:execute)
  query = M.Just_a_test_deletion.objects
  query.filter("name" => "test_bulk_update")
  @test query.count() == 1

  # #665: a filtered handler is the update's scope. `query` is filtered to the one row renamed
  # above, so the rows outside that scope keep their old names. Before #665 its filter was
  # discarded and all three rows were renamed; this assertion was changed deliberately.
  df.name .= "test_bulk_update_scoped"
  bulk_update(query, df, columns=["name"], match_on=["id"], show_query=:execute)
  @test M.Just_a_test_deletion.objects.filter("name" => "test_bulk_update_scoped").count() == 1
  @test query.count() == 0   # the handler kept its own scope: no row is still named "test_bulk_update"

  # A fresh handler carries no scope, so every row the DataFrame names is updated
  bulk_update(M.Just_a_test_deletion.objects, df, columns=["name"], match_on=["id"], show_query=:execute)
  @test M.Just_a_test_deletion.objects.filter("name" => "test_bulk_update_scoped").count() == 3
end

@testset "Single Update with joins" begin
  # Update a single joined row (driver with nationality filter) to verify F expressions invert cleanly
  query = M.Result.objects;
  query.filter("driverid__nationality" => "British", "resultid" => 1);
  query.values("resultid", "driverid__forename", "driverid__nationality", "points");
  df = query |> DataFrame
  query.update("points" => F("points") + 10)
  df = query |> DataFrame
  @test df[1, :points] == 20.0
  query.update("points" => F("points") - 10)

  # Apply the same pattern for a more complex join path to ensure unrelated joins stay stable
  query = M.Result.objects;
  query.filter("raceid__circuitid__name__@icontains" => "Monaco", "resultid" => 7654);
  query.values("resultid", "statusid__status", "driverid__forename", "driverid__nationality", "points");  
  query.update("points" => 11)
  df = query |> DataFrame
  @test df[1, :points] == 11.0
  query.update("points" => F("points") - 1)
  df = query |> DataFrame
  @test df[1, :points] == 10.0
  # query.update("points" => 10, show_query=:sql)

end

@testset "F Expression Updates" begin
  query = M.Just_a_test_deletion.objects
    query.exists() && query.delete(allow_delete_all = true)
  query.create("name" => "fexpr", "test_result" => 1, "test_result_set_default" => nothing)
  query.create("name" => "fexpr", "test_result" => 2, "test_result_set_default" => nothing)
  query.create("name" => "fexpr", "test_result" => 3, "test_result_set_default" => nothing)

  query.filter("test_result" => 1)

  # Update a value with a F expression so that test_result2 mirrors the filtered test_result
  query.update("test_result2" => F("test_result"))
  query2 = M.Just_a_test_deletion.objects
  df = query2 |> DataFrame
  @test df[df.test_result .== 1, :test_result2][1] == 1

  # Use F("test_result") + 1 to verify arithmetic on expressions
  query.update("test_result2" => F("test_result") + 1)
  df = query2 |> DataFrame
  @test df[df.test_result .== 1, :test_result2][1] == 2

  # Double the existing test_result2 using a second F expression
  query.update("test_result2" => F("test_result2") * 2)
  df = query2 |> DataFrame
  @test df[df.test_result .== 1, :test_result2][1] == 4

  # Divide test_result2 through another update to recover the original base
  query.update("test_result2" => F("test_result2") / 2)
  df = query2 |> DataFrame
  @test df[df.test_result .== 1, :test_result2][1] == 2

  # Use two F expressions in the same update to test expression addition
  query.update("test_result2" => F("test_result") + F("test_result"))
  df = query2 |> DataFrame
  @test df[df.test_result .== 1, :test_result2][1] == 2

  # Subtract one from F("test_result2") to ensure the builder handles subtraction
  query.update("test_result2" => F("test_result2") - 1)
  df = query2 |> DataFrame
  @test df[df.test_result .== 1, :test_result2][1] == 1

  # Set the expression column to missing to verify null propagation
  query.update("test_result2" => missing)
  df = query2 |> DataFrame
  @test ismissing(df[df.test_result .== 1, :test_result2][1])
end

@testset "F Expression Updates with Joins" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

    source_result = M.Result.objects.filter("resultid" => 1).values("resultid", "statusid", "driverid").list() |> first
    source_driver = M.Driver.objects.filter("driverid" => source_result[:driverid]).values("number").list() |> first

    try
        M.Just_a_test_deletion.objects.create(
            "name" => "joined-fexpr",
            "test_result" => source_result[:resultid],
            "test_result_set_default" => nothing
        )

        # Joined F expressions are a supported cross-table UPDATE path: the SET
        # clause may read from joined aliases while the WHERE still scopes the base row.
        # `test_result` is nullable, so its path joins LEFT, which UPDATE … FROM refuses: the
        # update declares it INNER, the rows with a result (#1430).
        M.Just_a_test_deletion.objects.on("test_result", join_type = "INNER").filter("name" => "joined-fexpr").update(
            "test_result2" => F("test_result__statusid")
        )
        row_after_status = M.Just_a_test_deletion.objects.filter("name" => "joined-fexpr").list() |> first
        @test row_after_status[:test_result2] == source_result[:statusid]

        M.Just_a_test_deletion.objects.on("test_result", join_type = "INNER").filter("name" => "joined-fexpr").update(
            "test_result2" => F("test_result__driverid__number")
        )
        row_after_driver_number = M.Just_a_test_deletion.objects.filter("name" => "joined-fexpr").list() |> first
        @test row_after_driver_number[:test_result2] == source_driver[:number]
    finally
        M.Just_a_test_deletion.objects.exists() &&
            M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# update(): a SET read through a nullable key is refused, and each spelling updates what it says (#1430)
# `test_result` is nullable, so `F("test_result__raceid")` joins `result` LEFT. UPDATE … FROM joined it
# in WHERE, so the row with no result was silently not updated. Expected: QueryBuildError and no row
# changed; `on("test_result", join_type = "INNER")` updates the one row with a result (`SET … FROM`);
# a correlated `Subquery` updates both rows and writes NULL where there is no result.
# ─────────────────────────────────────────────────────────────────────────────
@testset "update(): a SET read through a nullable key is refused, and each spelling updates what it says (#1430)" begin
    J = M.Just_a_test_deletion
    J.objects.exists() && J.objects.delete(allow_delete_all = true)
    try
        race = (M.Result.objects.filter("resultid" => 1).values("raceid").list() |> first)[:raceid]
        J.objects.create("name" => "uj-match", "test_result" => 1, "test_result2" => 2, "test_result_set_default" => nothing)
        J.objects.create("name" => "uj-none", "test_result" => nothing, "test_result2" => 2, "test_result_set_default" => nothing)
        rows() = Dict(r[:name] => r[:test_result2] for r in J.objects.values("name", "test_result2").list())

        # The LEFT join is refused before any SQL runs: nothing is written.
        err = try
            J.objects.filter("id__@gt" => 0).update("test_result2" => F("test_result__raceid")); nothing
        catch e
            e
        end
        @test err isa PormG.QueryBuildError
        @test rows() == Dict("uj-match" => 2, "uj-none" => 2)

        # INNER: only the row with a result is matched and updated.
        q = J.objects
        q.on("test_result", join_type = "INNER")
        q.filter("id__@gt" => 0)
        @test q.update("test_result2" => F("test_result__raceid")) == 1
        @test rows() == Dict("uj-match" => race, "uj-none" => 2)

        # Subquery: every row is updated, NULL where there is no result — what the LEFT join meant.
        sub = Subquery(M.Result.objects.filter("resultid" => OuterRef("test_result")).values("raceid"))
        @test J.objects.filter("id__@gt" => 0).update("test_result2" => sub) == 2
        after = rows()
        @test after["uj-match"] == race
        @test after["uj-none"] === missing || after["uj-none"] === nothing
    finally
        J.objects.exists() && J.objects.delete(allow_delete_all = true)
    end
end

@testset "Complex Join Updates and Date Arithmetic" begin
  # 1. Update using a value from a joined table (Cross-table update)
  query = M.Just_a_test_deletion.objects
    query.exists() && query.delete(allow_delete_all = true)
  query.create("name" => "temp", "test_result" => 1, "test_result_set_default" => nothing) # Result 1 driver is Lewis Hamilton
  
  # Join from Just_a_test_deletion -> Result -> Driver. `test_result` is nullable, so the path is
  # declared INNER: UPDATE … FROM refuses a LEFT join (#1430). On a handler of its own, so the read
  # below stays join-free.
  joined = M.Just_a_test_deletion.objects
  joined.on("test_result", join_type = "INNER")
  joined.filter("id__@gt" => 0)
  joined.update("name" => F("test_result__driverid__forename"))
  query.filter("id__@gt" => 0)

    updated_row = query.list() |> first
  @test updated_row[:name] == "Lewis"

  # 2. Date Arithmetic in Updates (Testing the dialect-specific date math)
  # Australian Grand Prix 2009 is 2009-03-29
  race_query = M.Race.objects.filter("raceid" => 1)
    original_row = race_query.list() |> first
  
  # Ensure we have Date objects for calculation (SQLite might return strings)
  orig_date = original_row[:date] isa String ? Date(original_row[:date]) : original_row[:date]
  
  # Add 7 days: 2009-03-29 + 7 = 2009-04-05
  race_query.update("date" => F("date") + 7)
    new_date_row = (race_query.list() |> first)
  new_date = new_date_row[:date] isa String ? Date(new_date_row[:date]) : new_date_row[:date]
  
  @test new_date == (orig_date + Dates.Day(7))
  
  # Subtract 7 days: Back to 2009-03-29
  race_query.update("date" => F("date") - 7)
    restored_row = (race_query.list() |> first)
  restored_date = restored_row[:date] isa String ? Date(restored_row[:date]) : restored_row[:date]
  @test restored_date == orig_date

  # 3. Period-based date arithmetic (#25): calendar-unit intervals (Month/Day/Week) that the
  #    integer-days path could not express. The result is checked against Julia's own Dates math
  #    using the SAME period value, so the assertion matches the interval semantics on both
  #    PostgreSQL and SQLite. The explicit restore below returns the row to its original date.
  delta = Dates.Month(1) + Dates.Day(15)   # CompoundPeriod → one make_interval / date(...) call
  race_query.update("date" => F("date") + delta)
  period_row = (race_query.list() |> first)
  period_date = period_row[:date] isa String ? Date(period_row[:date]) : period_row[:date]
  @test period_date == (orig_date + delta)

  # Subtraction with a single calendar unit (Week → 7 days), computed from the CURRENT value.
  race_query.update("date" => F("date") - Dates.Week(1))
  sub_row = (race_query.list() |> first)
  sub_date = sub_row[:date] isa String ? Date(sub_row[:date]) : sub_row[:date]
  @test sub_date == (period_date - Dates.Week(1))

  # Restore original just in case
  race_query.update("date" => orig_date)
end

# ─────────────────────────────────────────────────────────────────────────────
# Date arithmetic in an UPDATE against a TIMESTAMP column (#527).
#
# The testset above uses `Race.date`, a DATE column, and it stayed green throughout #527 — which is
# exactly why it could not catch the bug. On SQLite the TIMESTAMP wrapper rendered through
# `datetime(...)`, whose `YYYY-MM-DD HH:MM:SS` output is not the canonical `...T...+00:00` a
# DateTimeField stores. In a SELECT that meant a comparison matching nothing; in an UPDATE it was
# written straight INTO the column, and the damage outlived the query: the row stopped matching any
# canonical filter, and `list()` handed it back as a raw `String` because both the normalizer and the
# parser anchor on the `T` separator. Silent, persistent, and invisible to a DATE-only test.
#
# So what is asserted here is the round trip — write through the expression, read back, and check
# BOTH the Julia type and the instant — plus that the rewritten row is still findable by an ordinary
# filter, which is the property a non-canonical write destroys.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Date arithmetic in an UPDATE preserves the stored timestamp format (#527)" begin
  label  = "up527_ts_probe"
  marker = Dates.DateTime(2031, 8, 9, 7, 45, 0)
  shifted = marker + Dates.Day(1)

  # Pre-emptive cleanup before the try, matching the other writers of this table: `label` is
  # `unique = true`, so a row stranded by a killed run would fail the `create` on the next one.
  cleanup = M.Django_contract_scratch.objects
  cleanup.filter("label" => label)
  cleanup.exists() && cleanup.delete()

  try
    M.Django_contract_scratch.objects.create("label" => label, "event_time" => marker)

    probe = M.Django_contract_scratch.objects
    probe.filter("label" => label)
    probe.update("event_time" => F("event_time") + Dates.Day(1))

    read_back = M.Django_contract_scratch.objects
    read_back.filter("label" => label)
    row = read_back.values("label", "event_time").list() |> first
    stored = row[:event_time]

    # The type is the tell. A non-canonical write does not raise here — it degrades the column from
    # a timestamp to a `String`, which is how the corruption stayed invisible.
    @test !(stored isa AbstractString)
    # And it is the right instant, recomputed in Julia from the value that went in.
    @test Models.format_timezone_sql(stored) == Models.format_timezone_sql(shifted)

    # The decisive one: an ordinary filter must still find the row it just rewrote. This is the
    # property the old path destroyed — the row was still there, and unreachable.
    found = M.Django_contract_scratch.objects
    found.filter("event_time" => shifted, "label" => label)
    @test size(found.values("label") |> DataFrame, 1) == 1

    # The integer-days spelling writes through a different branch with the same defect, and it was
    # additionally truncating the time-of-day on a TIMESTAMP column.
    probe2 = M.Django_contract_scratch.objects
    probe2.filter("label" => label)
    probe2.update("event_time" => F("event_time") - 1)

    row2 = M.Django_contract_scratch.objects.filter("label" => label).values("event_time").list() |> first
    @test !(row2[:event_time] isa AbstractString)
    @test Models.format_timezone_sql(row2[:event_time]) == Models.format_timezone_sql(marker)
  finally
    M.Django_contract_scratch.objects.filter("label" => label).delete()
  end
end

@testset "Null and Missing handling in Updates" begin
  query = M.Just_a_test_deletion.objects
    query.exists() && query.delete(allow_delete_all = true)
  query.create("name" => "null_test", "test_result" => 1, "test_result2" => 1, "test_result_set_default" => nothing)
  
  # Update to nothing (NULL)
  query.filter("name" => "null_test").update("test_result2" => nothing)
    res1 = query.list() |> first
  @test ismissing(res1[:test_result2]) || isnothing(res1[:test_result2])
  
  # Update to missing (NULL)
  query.filter("name" => "null_test").update("test_result2" => 1) # set back
  query.filter("name" => "null_test").update("test_result2" => missing)
    res2 = query.list() |> first
  @test ismissing(res2[:test_result2]) || isnothing(res2[:test_result2])
end

@testset "Update Validation and Constraints" begin
    query = M.Just_a_test_deletion.objects
    query.exists() && query.delete(allow_delete_all = true)
    query.create("name" => "valid", "test_result" => 1, "test_result_set_default" => nothing)

    # Updates must be scoped by a WHERE clause. This protects callers from
    # accidentally mutating an entire table by forgetting a filter.
    err = try
        M.Just_a_test_deletion.objects.update("name" => "should_not_update_everything")
        nothing
    catch e
        e
    end
    @test err !== nothing
    # #197: the guard is now a typed ArgumentError with reworded message — assert both.
    @test err isa PormGError
    @test occursin("requires a filter", lowercase(string(err)))

    row_after_unfiltered_attempt = M.Just_a_test_deletion.objects.filter("name" => "valid").list() |> first
    @test row_after_unfiltered_attempt[:name] == "valid"
    
    # 1. Primary Key Protection: Attempting to update the ID field should throw
    @test_throws PormGError query.filter("name" => "valid").update("id" => 999)
    
    # 2. Max Length Validation: CharField default max_length is 250
    long_name = "a"^256
    @test_throws PormGError query.filter("name" => "valid").update("name" => long_name)
    
    # 3. Non-existent field: Should throw informative error
    @test_throws PormGError query.filter("name" => "valid").update("non_existent" => "foo")
end

@testset "Update inspection modes do not execute" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    M.Just_a_test_deletion.objects.create("name" => "inspect-update", "test_result" => 1, "test_result_set_default" => nothing)

    try
        inspection = M.Just_a_test_deletion.objects.filter("name" => "inspect-update").update(
            "name" => "should-not-land",
            show_query = :dict
        )

        @test inspection[:operation] == :update
        @test inspection[:model] == "just_a_test_deletion"
        @test occursin("update", lowercase(inspection[:sql_text]))
        @test inspection[:parameter_count] >= 2
        @test M.Just_a_test_deletion.objects.filter("name" => "inspect-update").count() == 1
        @test M.Just_a_test_deletion.objects.filter("name" => "should-not-land").count() == 0

        sql_text = M.Just_a_test_deletion.objects.filter("name" => "inspect-update").update(
            "test_result" => 12,
            show_query = :sql
        )
        @test sql_text isa String
        @test occursin("set", lowercase(sql_text))
        @test M.Just_a_test_deletion.objects.filter("test_result" => 12).count() == 0

        params = M.Just_a_test_deletion.objects.filter("name" => "inspect-update").update(
            "test_result" => 12,
            show_query = :params
        )
        @test params isa Vector
        @test 12 in params
        @test "inspect-update" in params

        none_result = M.Just_a_test_deletion.objects.filter("name" => "inspect-update").update(
            "name" => "still-not-landed",
            show_query = :none # useful for benchmarking the overhead of building an UPDATE without executing
        )
        @test isnothing(none_result)
        @test M.Just_a_test_deletion.objects.filter("name" => "still-not-landed").count() == 0

        @test_throws PormGError M.Just_a_test_deletion.objects.filter("name" => "inspect-update").update(
            "name" => "bad-mode",
            show_query = :bogus
        )
        @test M.Just_a_test_deletion.objects.filter("name" => "bad-mode").count() == 0
    finally
        M.Just_a_test_deletion.objects.exists() &&
            M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    end
end

@testset "Update Edge Cases: Zero matches and Multi-F" begin
    # Use fresh query objects for each step to avoid filter accumulation
    M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    M.Just_a_test_deletion.objects.create("name" => "multi_f", "test_result" => 10, "test_result2" => 20, "test_result_set_default" => nothing)
    
    # 1. Update matching zero rows: should not error and return 0
    @test M.Just_a_test_deletion.objects.filter("name" => "no_such_row").update("test_result" => 100) == 0
    
    # 2. Multiple F expressions in the same update
    M.Just_a_test_deletion.objects.filter("name" => "multi_f").update(
        "test_result" => F("test_result") + 5,
        "test_result2" => F("test_result2") * 2
    )
    res = M.Just_a_test_deletion.objects.filter("name" => "multi_f").list() |> first
    @test res[:test_result] == 15
    @test res[:test_result2] == 40
end

# ─────────────────────────────────────────────────────────────────────────────
# Bitwise Updates: Atomic Bitwise operations inside UPDATE, values(), and filter()
# Proves that bitwise overloads (&, |, ~, <<, >>, xor/⊻) execute cleanly end-to-end
# on actual database connections (both SQLite and PostgreSQL).
# ─────────────────────────────────────────────────────────────────────────────
@testset "Bitwise Updates and Filters" begin
  M.New_join_position.objects.exists() && M.New_join_position.objects.delete(allow_delete_all = true)
  # Seed row with flag value 5 (binary 0101)
  M.New_join_position.objects.create("description" => "bitwise", "result" => 5)

  # 1. filter() + values() with AND
  # (5 & 4) is 4, which is > 0, so the row should match.
  # We also project a masked value in values() using AND.
  query = M.New_join_position.objects.
    filter("description" => "bitwise", (F("result") & 4) > 0).
    values("description", "masked" => F("result") & 4)
  df = query |> DataFrame
  @test size(df, 1) == 1
  @test df[1, :masked] == 4

  # 2. update() with OR: set the 2nd bit (value 2), making 5 | 2 = 7
  M.New_join_position.objects.filter("description" => "bitwise").update("result" => F("result") | 2)
  row = M.New_join_position.objects.filter("description" => "bitwise").values("result").list() |> first
  @test row[:result] == 7

  # 3. update() with shift left: shift by 1, making 7 << 1 = 14
  M.New_join_position.objects.filter("description" => "bitwise").update("result" => F("result") << 1)
  row = M.New_join_position.objects.filter("description" => "bitwise").values("result").list() |> first
  @test row[:result] == 14

  # 4. update() with shift right: shift by 2, making 14 >> 2 = 3
  M.New_join_position.objects.filter("description" => "bitwise").update("result" => F("result") >> 2)
  row = M.New_join_position.objects.filter("description" => "bitwise").values("result").list() |> first
  @test row[:result] == 3

  # 5. update() with XOR: xor with 6, making 3 ⊻ 6 = 5
  M.New_join_position.objects.filter("description" => "bitwise").update("result" => F("result") ⊻ 6)
  row = M.New_join_position.objects.filter("description" => "bitwise").values("result").list() |> first
  @test row[:result] == 5

  # 6. A bitwise result is a signed integer, and `>>` is arithmetic, on every engine. MySQL computes
  # the operators on BIGINT UNSIGNED, so before #1130 phase 5b `~5` read 18446744073709551610 there and
  # `-8 >> 1` read 9223372036854775804. The oracle is Julia's own Int64 operators.
  row = M.New_join_position.objects.filter("description" => "bitwise").
    values("n" => ~F("result"), "o" => F("result") | -8, "s" => (F("result") - 13) >> 1,
           "x" => F("result") ⊻ -1, "l" => (F("result") - 6) << 2).list() |> first
  @test Int64.((row[:n], row[:o], row[:s], row[:x], row[:l])) == (~5, 5 | -8, (5 - 13) >> 1, xor(5, -1), (5 - 6) << 2)
  # 7. ... and an UPDATE writes it: `~5` is -6, which an unsigned result could not store.
  M.New_join_position.objects.filter("description" => "bitwise").update("result" => ~F("result"))
  row = M.New_join_position.objects.filter("description" => "bitwise").values("result").list() |> first
  @test row[:result] == -6
end

# ─────────────────────────────────────────────────────────────────────────────
# Update filters: Qor must update exactly the OR-matched rows
# Selection tests already cover Qor for reads. This block keeps the mutation path
# honest by proving an OR filter feeds the UPDATE WHERE clause without widening
# to unrelated rows.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Update with Qor filters" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

    result_rows = M.Result.objects.order_by("resultid").limit(3).values("resultid").list()
    @test length(result_rows) == 3
    result_ids = [row[:resultid] for row in result_rows]

    M.Just_a_test_deletion.objects.create("name" => "qor-target-a", "test_result" => result_ids[1], "test_result_set_default" => nothing)
    M.Just_a_test_deletion.objects.create("name" => "qor-target-b", "test_result" => result_ids[2], "test_result_set_default" => nothing)
    M.Just_a_test_deletion.objects.create("name" => "qor-skip", "test_result" => result_ids[3], "test_result_set_default" => nothing)

    query = M.Just_a_test_deletion.objects
    query.filter(Qor("name" => "qor-target-a", "test_result" => result_ids[2]))
    query.update("test_result2" => 77)

    rows = M.Just_a_test_deletion.objects.order_by("id").list()
    by_name = Dict(row[:name] => row for row in rows)

    @test by_name["qor-target-a"][:test_result2] == 77
    @test by_name["qor-target-b"][:test_result2] == 77
    @test by_name["qor-skip"][:test_result2] === nothing || ismissing(by_name["qor-skip"][:test_result2])
end

@testset "Transaction Rollback in Updates" begin
    # run_in_transaction wraps the block in BEGIN/COMMIT and issues ROLLBACK on any
    # exception. The error trigger here is PormG's ORM-layer PK protection, which
    # throws before sending SQL. That is intentional: it proves that ANY Julia
    # exception inside the block — not just a DB constraint — causes the whole
    # transaction to roll back. The key assertion is that row1 retains its
    # pre-transaction value (10), not the value written before the error (11).
    db_key = PORMG_DB_FOLDER

    M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
    M.Just_a_test_deletion.objects.create("name" => "row1", "test_result" => 10, "test_result_set_default" => nothing)
    M.Just_a_test_deletion.objects.create("name" => "row2", "test_result" => 20, "test_result_set_default" => nothing)
    @test M.Just_a_test_deletion.objects.count() == 2

    try
        err = try
            PormG.run_in_transaction(db_key) do
                # This update executes successfully within the transaction.
                M.Just_a_test_deletion.objects.filter("name" => "row1").update("test_result" => 11)

                # This throws at the ORM layer (PK protection) and triggers ROLLBACK,
                # undoing the row1 update above.
                M.Just_a_test_deletion.objects.filter("name" => "row2").update("id" => 999)
            end
            nothing
        catch e
            e
        end
        @test err !== nothing
        @test occursin("id", lowercase(sprint(showerror, err))) || occursin("primary", lowercase(sprint(showerror, err)))

        # row1 must be back to 10 — the proof that the transaction rolled back.
        res1 = M.Just_a_test_deletion.objects.filter("name" => "row1").list() |> first
        @test res1[:test_result] == 10

        # row2 was never the update target; its value being 20 does not prove rollback
        # but confirms no unintended side-effect touched it either.
        res2 = M.Just_a_test_deletion.objects.filter("name" => "row2").list() |> first
        @test res2[:test_result] == 20
    finally
        M.Just_a_test_deletion.objects.exists() &&
            M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
    end
end

@testset "Advanced Update Scenarios" begin
    # Use fresh objects for each test to avoid filter accumulation
    
    @testset "CASE Expressions in SET" begin
        # Reset table
        M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
        
        M.Just_a_test_deletion.objects.create("name" => "row1", "test_result" => 10, "test_result_set_default" => nothing)
        M.Just_a_test_deletion.objects.create("name" => "row2", "test_result" => 20, "test_result_set_default" => nothing)
        
        # Update using CASE: if name is row1, set result to 100, else 200
        # PormG requires a filter for updates
        M.Just_a_test_deletion.objects.filter("id__@gt" => 0).update("test_result" => Case(
            When(Q("name" => "row1"), then=100),
            default=200
        ))
        
        res1 = M.Just_a_test_deletion.objects.filter("name" => "row1").list() |> first
        @test res1[:test_result] == 100
        
        res2 = M.Just_a_test_deletion.objects.filter("name" => "row2").list() |> first
        @test res2[:test_result] == 200
    end

    @testset "Deep Join Chains (A->B->C->D)" begin
        # Result -> Race -> Circuit -> country (verified parameter ordering)
        M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
        M.Just_a_test_deletion.objects.create("name" => "temp", "test_result" => 1, "test_result_set_default" => nothing) # Result 1 = Lewis Hamilton, British, Australian GP, Australia
        
        # We use a value from 3 levels deep: Result -> Race -> Circuit -> Name. `test_result` is
        # nullable, so its path is declared INNER: UPDATE … FROM refuses a LEFT join (#1430).
        M.Just_a_test_deletion.objects.on("test_result", join_type = "INNER").filter(
            "test_result__raceid__circuitid__country" => "Australia",
            "test_result__driverid__nationality" => "British"
        ).update("name" => F("test_result__raceid__circuitid__name"))
        
        res = M.Just_a_test_deletion.objects.filter("test_result" => 1).list() |> first
        @test res[:name] == "Albert Park Grand Prix Circuit"
    end

    # ─────────────────────────────────────────────────────────────────────────
    # Forward FK anti-join UPDATE: mutate base FK columns safely
    # A LEFT anti-join on a forward FK must preserve SELECT semantics when the
    # UPDATE targets base-table columns, including nullable FK columns. The SQL
    # should target primary keys through a subquery instead of flattening the
    # LEFT JOIN into an impossible UPDATE FROM predicate.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "Forward-FK anti-join UPDATE via Primary Key Subquery" begin
        # 1. Reset
        M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

        result_rows = M.Result.objects.order_by("resultid").limit(2).values("resultid").list()
        @test length(result_rows) == 2
        first_result = result_rows[1]
        second_result = result_rows[2]

        # 2. Create one row with a valid relation, one without
        M.Just_a_test_deletion.objects.create(
            "name"                    => "has_result",
            "test_result"             => first_result[:resultid],
            "test_result_set_default" => nothing
        )
        M.Just_a_test_deletion.objects.create(
            "name"                    => "no_result",
            "test_result"             => nothing,
            "test_result_set_default" => nothing
        )

        # The anti-join matches the row without a joined Result. Mutating the FK
        # itself proves the base-table SET path is not limited to plain columns.
        anti_join_update = M.Just_a_test_deletion.objects
        anti_join_update.filter("test_result__resultid__@isnull" => true)
        anti_join_update.update(
            "name" => "updated_no_result",
            "test_result" => second_result[:resultid]
        )

        rows_after_anti_join = M.Just_a_test_deletion.objects.order_by("id").list()
        by_name_after_anti_join = Dict(row[:name] => row for row in rows_after_anti_join)

        @test by_name_after_anti_join["has_result"][:test_result] == first_result[:resultid]
        @test by_name_after_anti_join["updated_no_result"][:test_result] == second_result[:resultid]

        # The original user-facing repair shape nulls a nullable FK through a
        # joined predicate. With real FK constraints we cannot seed a dangling FK,
        # so this uses a valid joined row and proves the nullable FK SET path.
        null_fk_update = M.Just_a_test_deletion.objects
        null_fk_update.filter("name" => "updated_no_result", "test_result__resultid" => second_result[:resultid])
        null_fk_update.update("test_result" => nothing)

        row1 = M.Just_a_test_deletion.objects.filter("name" => "has_result").list() |> first
        row2 = M.Just_a_test_deletion.objects.filter("name" => "updated_no_result").list() |> first

        @test row1[:test_result] == first_result[:resultid]
        @test row2[:test_result] === nothing || ismissing(row2[:test_result])
    end

    @testset "Subquery in WHERE" begin
        M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
        M.Just_a_test_deletion.objects.create("name" => "target", "test_result" => 1, "test_result_set_default" => nothing)
        M.Just_a_test_deletion.objects.create("name" => "other", "test_result" => 2, "test_result_set_default" => nothing)
        
        # Subquery: select resultids for British drivers
        # Result 1 is Lewis Hamilton (British)
        subquery = M.Result.objects.filter("driverid__nationality" => "British").values("resultid")
        
        # Update where test_result is in subquery
        M.Just_a_test_deletion.objects.filter("test_result__@in" => subquery).update("name" => "updated_by_subquery")
        
        @test M.Just_a_test_deletion.objects.filter("name" => "updated_by_subquery").count() == 1
    end

    # ─────────────────────────────────────────────────────────────────────────
    # bulk_update pre-flight validation rejects ALL rows when ANY row is invalid
    #
    # The error trigger (`"a"^300`) is caught by ORM-layer max_length validation
    # before any SQL is sent. This is validation-layer all-or-nothing, NOT
    # transactional rollback after partial DB execution. The key proof is that
    # row1 (which would have passed validation) is still unchanged in the DB.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "Bulk Update pre-flight validation rejects all rows on error" begin
        M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
        M.Just_a_test_deletion.objects.create("name" => "row1", "test_result" => 1, "test_result_set_default" => nothing)
        M.Just_a_test_deletion.objects.create("name" => "row2", "test_result" => 2, "test_result_set_default" => nothing)

        try
            # order_by ensures df[1] is always row1 (test_result=1) and df[2] is row2
            df = M.Just_a_test_deletion.objects.order_by("test_result") |> DataFrame
            df[1, :name] = "success1"
            df[2, :name] = "a"^300 # Triggers max_length validation on the second row

            err = try
                bulk_update(M.Just_a_test_deletion.objects, df, columns=["name"], match_on=["id"])
                nothing
            catch e
                e
            end
            @test err !== nothing
            @test occursin("bulk_update", lowercase(sprint(showerror, err)))

            # Neither row must have been written: the validation pass rejected the
            # entire batch before sending any SQL.
            res1 = M.Just_a_test_deletion.objects.filter("test_result" => 1).list() |> first
            res2 = M.Just_a_test_deletion.objects.filter("test_result" => 2).list() |> first
            @test res1[:name] == "row1"
            @test res2[:name] == "row2"
        finally
            M.Just_a_test_deletion.objects.exists() &&
                M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
        end
    end

      @testset "Bulk Update rejects duplicate dynamic filter keys" begin
        M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
        M.Just_a_test_deletion.objects.create("name" => "dup-key-row-1", "test_result" => 1, "test_result_set_default" => nothing)
        M.Just_a_test_deletion.objects.create("name" => "dup-key-row-2", "test_result" => 2, "test_result_set_default" => nothing)

        seeded = M.Just_a_test_deletion.objects.order_by("id") |> DataFrame
        duplicate_id = seeded[1, :id]

        dup_df = DataFrame(
          id = [duplicate_id, duplicate_id],
          name = ["dup-target-a", "dup-target-b"]
        )

        err = try
          bulk_update(M.Just_a_test_deletion.objects, dup_df, columns = ["name"], match_on = ["id"])
          nothing
        catch e
          e
        end

        @test err !== nothing
        @test occursin("duplicate dynamic filter key", lowercase(string(err)))

        row1 = M.Just_a_test_deletion.objects.filter("name" => "dup-key-row-1").list() |> first
        row2 = M.Just_a_test_deletion.objects.filter("name" => "dup-key-row-2").list() |> first
        @test row1[:id] == duplicate_id
        @test row1[:name] == "dup-key-row-1"
        @test row2[:name] == "dup-key-row-2"
      end

    @testset "Bulk Operations Mapping Adaptor" begin
        # This test ensures that the 'Adaptor' strategy correctly maps DataFrame columns
        # to Model fields without renaming the original DataFrame columns.
        
        M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
        
        @testset "bulk_insert with explicit mapping" begin
            # DataFrame has names different from model
            # Model fields: name, test_result
            df = DataFrame(
                "input_name" => ["Mapped1", "Mapped2"],
                "input_result" => [100, 200]
            )
            
            # Map columns explicitly
            bulk_insert(M.Just_a_test_deletion, df, 
                columns=["input_name" => "name", "input_result" => "test_result"])
            
            @test M.Just_a_test_deletion.objects.filter("name" => "Mapped1").count() == 1
            @test M.Just_a_test_deletion.objects.filter("name" => "Mapped2", "test_result" => 200).count() == 1
            
            # Verify DataFrame columns were NOT renamed
            @test "input_name" in names(df)
            @test !("name" in names(df))
        end
        
        @testset "bulk_update with explicit mapping and filter mapping" begin
            # Get IDs for the rows we just inserted
            df_ids = M.Just_a_test_deletion.objects.filter("name__@contains" => "Mapped") |> DataFrame
            
            update_df = DataFrame(
                "record_id" => df_ids.id,
                "update_val" => [101, 201]
            )
            
            # Map all necessary columns in 'columns'
            # Use 'filters' to specify which fields identify the row
            bulk_update(M.Just_a_test_deletion, update_df, 
                columns=["update_val" => "test_result", "record_id" => "id"], 
                match_on=["id"])
            
            res1 = M.Just_a_test_deletion.objects.filter("name" => "Mapped1").list() |> first
            @test res1[:test_result] == 101
            
            # Verify DataFrame columns were NOT renamed
            @test "record_id" in names(update_df)
            @test !("id" in names(update_df))
        end
        
        @testset "Auto-detect rejects case-only column mismatch" begin
            # Model field is 'name' (lowercase); DataFrame has 'NAME' (uppercase).
            # Auto-detect is case-sensitive: a column differing only in case no longer
            # folds — it raises, and nothing is inserted.
            df = DataFrame("NAME" => ["CaseTest"], "TEST_RESULT" => [50])

            err = try
                bulk_insert(M.Just_a_test_deletion, df)   # columns=nothing → auto-detect
                nothing
            catch e
                e
            end
            @test err isa PormGError
            @test occursin("case", lowercase(sprint(showerror, err)))
            # The failed call must not have inserted the row.
            @test M.Just_a_test_deletion.objects.filter("name" => "CaseTest").count() == 0
            @test "NAME" in names(df)
        end

        @testset "Mixed Static and Dynamic Filters" begin
            query = M.Just_a_test_deletion.objects
            query.exists() && query.delete(allow_delete_all = true)
            
            # Setup: Cat1 (update) and Cat2 (skip)
            query.create("name" => "Cat1", "test_result" => 10, "test_result_set_default" => nothing)
            query.create("name" => "Cat1", "test_result" => 20, "test_result_set_default" => nothing)
            query.create("name" => "Cat2", "test_result" => 30, "test_result_set_default" => nothing)
            
            ids = query.order_by("id").list()
            
            df = DataFrame(
                "df_id" => [ids[1][:id], ids[2][:id], ids[3][:id]],
                "new_val" => [100, 200, 300]
            )
            
            # Update points for specific IDs BUT only if category is Cat1.
            # #107: all df→field mappings live in columns=; match_on selects the
            # merge key by field name (a field in both is matched, never SET).
            # A fresh handler: `query` carries the order_by from the list() above, which an UPDATE
            # cannot express and bulk_update refuses (#665).
            bulk_update(M.Just_a_test_deletion.objects, df,
                columns=["new_val" => "test_result", "df_id" => "id"],
                match_on=["id"],              # Dynamic (merge key)
                filters=["name" => "Cat1"]    # Static (Query criteria)
            )
            
            # Verify with a fresh query to include all categories
            results = M.Just_a_test_deletion.objects.order_by("id").list()
            @test length(results) == 3
            @test results[1][:test_result] == 100
            @test results[2][:test_result] == 200
            @test results[3][:test_result] == 30    # Remains 30 because name was Cat2
        end

            @testset "bulk_update with lookup operators in filters" begin
              # Production code combines DataFrame-driven row matching with static
              # lookup filters. Keep this here so the regression stays on the bulk
              # UPDATE path instead of relying on lower-level WHERE builder tests.
              M.Just_a_test_deletion.objects.exists() && M.Just_a_test_deletion.objects.delete(allow_delete_all=true)

              M.Just_a_test_deletion.objects.create("name" => "lookup_test_1", "test_result" => 1, "test_result_set_default" => nothing)
              M.Just_a_test_deletion.objects.create("name" => "lookup_test_2", "test_result" => 2, "test_result_set_default" => nothing)
              M.Just_a_test_deletion.objects.create("name" => "lookup_test_3", "test_result" => 3, "test_result_set_default" => nothing)
              M.Just_a_test_deletion.objects.create("name" => "lookup_test_4", "test_result" => 4, "test_result_set_default" => nothing)

              q = M.Just_a_test_deletion.objects.filter("name" => "lookup_test_1")
              q.update("test_result2" => 1)

              query = M.Just_a_test_deletion.objects
              df = query.filter("name__@icontains" => "lookup_test").order_by("id") |> DataFrame

              for row in eachrow(df)
                row.name = "updated_$(row.id)"
              end

              bulk_update(M.Just_a_test_deletion.objects, df,
                columns=["name"],
                match_on=["id"],
                filters=["test_result2__@isnull" => true, "test_result__@in" => [2, 3]])

              row1 = M.Just_a_test_deletion.objects.filter("test_result" => 1).list() |> first
              row2 = M.Just_a_test_deletion.objects.filter("test_result" => 2).list() |> first
              row3 = M.Just_a_test_deletion.objects.filter("test_result" => 3).list() |> first
              row4 = M.Just_a_test_deletion.objects.filter("test_result" => 4).list() |> first

              @test row1[:name] == "lookup_test_1"
              @test row2[:name] == "updated_$(row2[:id])"
              @test row3[:name] == "updated_$(row3[:id])"
              @test row4[:name] == "lookup_test_4"
            end

    end
end


        # ─────────────────────────────────────────────────────────────────────────────
        # Bulk Update: mixed-type payload executes end-to-end with string-backed FKs
        #
        # This reproduces the production shape more closely than the existing SQL-only
        # inspection tests: a bulk_update against a real table with a required FK, a
        # nullable FK, a DateField, a BooleanField, and a plain text field. The FK
        # values are passed as AbstractString fragments instead of Int64 so the ORM has
        # to validate them and the database has to enforce the live constraints.
        # ─────────────────────────────────────────────────────────────────────────────
        @testset "Bulk Update mixed-type payload accepts string-backed FK ids and missing" begin
            _clear_bulk_update_scratch_rows!()

            try
                required_ids, optional_ids = _seed_bulk_update_scratch_parents!(
                    ["req-a", "req-b"],
                    ["opt-a", "opt-b"],
                )

                row_a = M.Bulk_update_payload_scratch.objects.create(
                    "label" => "payload-a",
                    "required_parent_id" => required_ids["req-a"],
                    "optional_parent_id" => optional_ids["opt-a"],
                    "event_date" => Date(2024, 1, 10),
                    "is_active" => false,
                )
                row_b = M.Bulk_update_payload_scratch.objects.create(
                    "label" => "payload-b",
                    "required_parent_id" => required_ids["req-b"],
                    "optional_parent_id" => optional_ids["opt-b"],
                    "event_date" => Date(2024, 1, 11),
                    "is_active" => true,
                )

                update_df = DataFrame(
                    id = [row_a[:id], row_b[:id]],
                    label = ["payload-a-updated", "payload-b-updated"],
                    required_parent_id = Any[
                        _bulk_update_scratch_fk_string(required_ids["req-b"]),
                        _bulk_update_scratch_fk_string(required_ids["req-a"]),
                    ],
                    optional_parent_id = Any[
                        _bulk_update_scratch_fk_string(optional_ids["opt-b"]),
                        missing,
                    ],
                    event_date = ["2024-02-10", "2024-02-11"],
                    is_active = [true, false],
                )

                bulk_update(
                    M.Bulk_update_payload_scratch.objects,
                    update_df,
                    columns = ["label", "required_parent_id", "optional_parent_id", "event_date", "is_active"],
                    match_on = ["id"],
                )

                persisted_rows = M.Bulk_update_payload_scratch.objects.order_by("id").list()
                by_id = Dict(row[:id] => row for row in persisted_rows)

                @test by_id[row_a[:id]][:label] == "payload-a-updated"
                @test by_id[row_a[:id]][:required_parent_id] == required_ids["req-b"]
                @test by_id[row_a[:id]][:optional_parent_id] == optional_ids["opt-b"]
                @test _bulk_update_scratch_to_date(by_id[row_a[:id]][:event_date]) == Date(2024, 2, 10)
                @test _bulk_update_scratch_to_bool(by_id[row_a[:id]][:is_active]) == true

                @test by_id[row_b[:id]][:label] == "payload-b-updated"
                @test by_id[row_b[:id]][:required_parent_id] == required_ids["req-a"]
                @test by_id[row_b[:id]][:optional_parent_id] === nothing || ismissing(by_id[row_b[:id]][:optional_parent_id])
                @test _bulk_update_scratch_to_date(by_id[row_b[:id]][:event_date]) == Date(2024, 2, 11)
                @test _bulk_update_scratch_to_bool(by_id[row_b[:id]][:is_active]) == false
            finally
                _clear_bulk_update_scratch_rows!()
            end
        end

        # ─────────────────────────────────────────────────────────────────────────────
        # Bulk Update: ImageField/FileField source column casts correctly (#309)
        #
        # `bulk_update`'s CTE used to cast every source column to `field.type` lowercased.
        # ImageField/FileField's `.type` is "BLOB" (shared with BinaryField) but the column
        # itself renders as TEXT — casting to the literal `::blob` fails outright on
        # PostgreSQL with `type "blob" does not exist`. This reproduces that statement
        # end-to-end; SQLite emits no cast at all, so it was never affected and must keep
        # passing unchanged.
        # ─────────────────────────────────────────────────────────────────────────────
        @testset "Bulk Update casts an ImageField/FileField source column correctly" begin
            _clear_bulk_update_scratch_rows!()

            try
                required_ids, _ = _seed_bulk_update_scratch_parents!(["req-photo"], String[])

                row = M.Bulk_update_payload_scratch.objects.create(
                    "label" => "payload-photo",
                    "required_parent_id" => required_ids["req-photo"],
                    "photo" => "uploads/before.jpg",
                )

                update_df = DataFrame(
                    id = [row[:id]],
                    photo = ["uploads/after.jpg"],
                )

                bulk_update(
                    M.Bulk_update_payload_scratch.objects,
                    update_df,
                    columns = ["photo"],
                    match_on = ["id"],
                )

                persisted = M.Bulk_update_payload_scratch.objects.order_by("id").list()
                by_id = Dict(Int64(persisted_row[:id]) => persisted_row for persisted_row in persisted)
                @test by_id[row[:id]][:photo] == "uploads/after.jpg"
            finally
                _clear_bulk_update_scratch_rows!()
            end
        end

        # ─────────────────────────────────────────────────────────────────────────────
        # Bulk Update: chunk_size splits one payload across multiple statements
        #
        # The production call uses chunk_size=500. This regression forces the same code
        # path with chunk_size=2 so a five-row DataFrame crosses chunk boundaries and
        # the final persisted state proves every batch used the right dynamic row key.
        # ─────────────────────────────────────────────────────────────────────────────
        @testset "Bulk Update chunking applies all batches for mixed-type payloads" begin
            _clear_bulk_update_scratch_rows!()

            try
                required_ids, optional_ids = _seed_bulk_update_scratch_parents!(
                    ["req-left", "req-right"],
                    ["opt-left", "opt-right"],
                )

                seeded_rows = [
                    M.Bulk_update_payload_scratch.objects.create(
                        "label" => "chunk-seed-$(index)",
                        "required_parent_id" => required_ids["req-left"],
                        "optional_parent_id" => optional_ids["opt-left"],
                        "event_date" => Date(2024, 3, index),
                        "is_active" => false,
                    )
                    for index in 1:5
                ]

                update_df = DataFrame(
                    id = [row[:id] for row in seeded_rows],
                    label = ["chunk-updated-$(index)" for index in 1:5],
                    required_parent_id = Any[
                        _bulk_update_scratch_fk_string(required_ids[index % 2 == 1 ? "req-right" : "req-left"])
                        for index in 1:5
                    ],
                    optional_parent_id = Any[
                        index in (2, 4) ? missing : _bulk_update_scratch_fk_string(optional_ids[index % 2 == 1 ? "opt-right" : "opt-left"])
                        for index in 1:5
                    ],
                    event_date = [Dates.format(Date(2024, 4, index), "yyyy-mm-dd") for index in 1:5],
                    is_active = [index % 2 == 0 for index in 1:5],
                )

                chunked = bulk_update(
                    M.Bulk_update_payload_scratch.objects,
                    update_df,
                    columns = ["label", "required_parent_id", "optional_parent_id", "event_date", "is_active"],
                    match_on = ["id"],
                    chunk_size = 2,
                )
                # Matched rows summed over the three chunks (#670); the last chunk alone is 1.
                @test chunked == (count = 5, rows = nothing)

                persisted_rows = M.Bulk_update_payload_scratch.objects.order_by("id").list()
                by_id = Dict(row[:id] => row for row in persisted_rows)

                observed = [
                    begin
                        persisted = by_id[seeded[:id]]
                        (
                            persisted[:label],
                            persisted[:required_parent_id],
                            persisted[:optional_parent_id] === nothing || ismissing(persisted[:optional_parent_id]) ? nothing : persisted[:optional_parent_id],
                            _bulk_update_scratch_to_date(persisted[:event_date]),
                            _bulk_update_scratch_to_bool(persisted[:is_active]),
                        )
                    end
                    for (index, seeded) in enumerate(seeded_rows)
                ]
                expected = [
                    (
                        "chunk-updated-$(index)",
                        required_ids[index % 2 == 1 ? "req-right" : "req-left"],
                        index in (2, 4) ? nothing : optional_ids[index % 2 == 1 ? "opt-right" : "opt-left"],
                        Date(2024, 4, index),
                        index % 2 == 0,
                    )
                    for index in 1:5
                ]
                @test observed == expected
            finally
                _clear_bulk_update_scratch_rows!()
            end
        end

        # ─────────────────────────────────────────────────────────────────────────────
        # Bulk Update: FK value 0 can reference a real parent row
        #
        # Some schemas legitimately use primary key 0 in reference tables. This
        # regression ensures bulk_update passes 0 through validation and lets the
        # live FK constraint accept it when the parent row exists.
        # Parity: test_inserts.jl — "Bulk scratch payload: bulk_insert" / zero-valued FK.
        # ─────────────────────────────────────────────────────────────────────────────
        @testset "Bulk Update accepts zero-valued constrained FK columns" begin
            _clear_bulk_update_scratch_rows!()

            try
                required_ids, optional_ids = _seed_bulk_update_scratch_parents!(
                    ["req-only"],
                    ["opt-only"],
                )

                seeded = M.Bulk_update_payload_scratch.objects.create(
                    "label" => "zero-fk-target",
                    "required_parent_id" => required_ids["req-only"],
                    "optional_parent_id" => optional_ids["opt-only"],
                    "event_date" => Date(2024, 5, 1),
                    "is_active" => true,
                )

                zero_parent = M.Bulk_update_optional_parent_scratch.objects.create(
                    "id" => 0,
                    "label" => "opt-zero",
                )
                @test zero_parent[:id] == 0

                zero_update = DataFrame(
                    id = [seeded[:id]],
                    optional_parent_id = Any["0"],
                )

                bulk_update(
                    M.Bulk_update_payload_scratch.objects,
                    zero_update,
                    columns = ["optional_parent_id"],
                    match_on = ["id"],
                )

                persisted = M.Bulk_update_payload_scratch.objects.filter("id" => seeded[:id]).list() |> first
                @test persisted[:optional_parent_id] == 0
                @test persisted[:label] == "zero-fk-target"
            finally
                _clear_bulk_update_scratch_rows!()
            end
        end

        # ─────────────────────────────────────────────────────────────────────────────
        # Bulk Update: a mid-chunk DB failure rolls back every chunk (#85)
        #
        # bulk_update wraps its multi-chunk loop in a single transaction on both
        # backends, so if a later chunk fails, the already-flushed earlier chunks roll
        # back too. Before the fix this wrap was gated to PostgreSQL only, so on SQLite
        # each chunk auto-committed and chunk-K's failure left chunks 1…K-1 persisted.
        #
        # Trigger choice: a UNIQUE index, not an FK. UNIQUE has always been enforced on both
        # backends, which is what makes it a reliable mid-chunk failure. (Before #276 an FK was
        # additionally unusable here because SQLite did not enforce foreign keys at all; it does
        # now, so an FK would also work — UNIQUE is kept because it needs no parent-row fixture.)
        # And unlike a pre-flight
        # validation error (bad length / wrong type), a UNIQUE collision passes
        # validation (999 is a valid integer) and only fails once the chunk hits the DB —
        # which is exactly the transactional path under test. On PostgreSQL this passes
        # both before and after the fix (already wrapped); on SQLite it fails before the
        # fix and passes after.
        # ─────────────────────────────────────────────────────────────────────────────
        @testset "Bulk Update is atomic on a mid-chunk DB failure" begin
            _clear_bulk_update_scratch_rows!()
            pool = PormG.config[PORMG_DB_FOLDER].connections
            unique_index_name = "ux_bulk_update_payload_atomic"

            try
                # Seed one required parent plus five payload rows with distinct
                # nullable_int values (101..105) and known labels ("orig-1".."orig-5").
                required_ids, _ = _seed_bulk_update_scratch_parents!(["req-atomic"], String[])
                req_id = required_ids["req-atomic"]

                seeded_rows = [
                    M.Bulk_update_payload_scratch.objects.create(
                        "label" => "orig-$(index)",
                        "required_parent_id" => req_id,
                        "nullable_int" => 100 + index,
                    )
                    for index in 1:5
                ]
                seeded_ids = [Int64(row[:id]) for row in seeded_rows]

                # Enforce uniqueness on nullable_int at the DB. Created after seeding, when
                # the values are already distinct, so the index builds cleanly.
                # MySQL has no `IF NOT EXISTS` on an index; each engine's own statement (#1179).
                create_index = "CREATE UNIQUE INDEX IF NOT EXISTS \"$(unique_index_name)\" " *
                               "ON \"bulk_update_payload_scratch\" (\"nullable_int\")"
                PormG.ConnectionPool.fetch(pool, by_engine(postgres = create_index, sqlite = create_index,
                    mysql = "CREATE UNIQUE INDEX `$(unique_index_name)` ON `bulk_update_payload_scratch` (`nullable_int`)"))

                # chunk_size=2 → chunk 1 = rows 1-2, chunk 2 = rows 3-4, chunk 3 = row 5.
                # Row 1 sets nullable_int=999 (chunk 1, succeeds); row 3 also sets 999
                # (chunk 2), colliding with row 1 → UNIQUE violation mid-operation.
                update_df = DataFrame(
                    id = seeded_ids,
                    label = ["upd-$(index)" for index in 1:5],
                    nullable_int = [index in (1, 3) ? 999 : 100 + index for index in 1:5],
                )

                err = try
                    Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
                        bulk_update(
                            M.Bulk_update_payload_scratch.objects,
                            update_df,
                            columns = ["label", "nullable_int"],
                            match_on = ["id"],
                            chunk_size = 2,
                        )
                    end
                    nothing
                catch e
                    e
                end
                @test err !== nothing
                # Assert the throw is the UNIQUE collision itself (raw DB error propagates
                # unwrapped through run_in_transaction), not a pre-flight reject — otherwise a
                # future validation that rejected 999 before any chunk ran would leave every row
                # unchanged and pass the atomicity checks below trivially. SQLite: "UNIQUE
                # constraint failed"; PostgreSQL: "duplicate key value violates unique constraint". MySQL's
                # text quotes the value, so it is not carried, and the error names the index instead.
                @test by_engine(postgres = () -> occursin(r"unique|duplicate"i, string(err)),
                                sqlite = () -> occursin(r"unique|duplicate"i, string(err)),
                                mysql = () -> err isa PormG.IntegrityError && err.constraint == unique_index_name)()

                # Atomicity: the mid-chunk failure must roll back EVERY chunk, including the
                # already-flushed first chunk. Pre-fix on SQLite, chunk 1 auto-committed and
                # row 1 would read back as "upd-1" / 999.
                persisted = M.Bulk_update_payload_scratch.objects.order_by("id").list()
                by_id = Dict(Int64(row[:id]) => row for row in persisted)
                for (index, id) in enumerate(seeded_ids)
                    row = by_id[id]
                    @test row[:label] == "orig-$(index)"
                    @test row[:nullable_int] == 100 + index
                end
            finally
                try
                    PormG.ConnectionPool.fetch(pool, by_engine(postgres = "DROP INDEX IF EXISTS \"$(unique_index_name)\"",
                        sqlite = "DROP INDEX IF EXISTS \"$(unique_index_name)\"",
                        mysql = "DROP INDEX `$(unique_index_name)` ON `bulk_update_payload_scratch`"))
                catch
                    # Index may never have been created (e.g. seeding failed) — safe to ignore.
                end
                _clear_bulk_update_scratch_rows!()
            end
        end

        # ─────────────────────────────────────────────────────────────────────────────
        # Bulk Update auto-chunks below the backend bind-parameter limit (#84)
        #
        # bulk_update wires the parameter-limit cap at its own flush site, separate from
        # bulk_insert's — so the pure-math unit test alone can't prove bulk_update uses
        # it. This gates that wiring cheaply: `show_query = :sql` builds the UPDATE
        # statements WITHOUT a DB round-trip (no rows to seed) and returns one entry per
        # chunk. Each row binds one param per SET column plus the id match key (8 total),
        # so a single un-chunked statement of nrows × 8 would exceed the backend ceiling.
        # With chunk_size == nrows: pre-fix (uncapped) that is one statement → a lone SQL
        # String; post-fix the chunk auto-caps to fld(limit, 8) so nrows splits into
        # exactly two chunks → a 2-element Vector. Reverting the cap makes `res` a String
        # and fails the `isa Vector` assertion (mutation gate).
        #
        # That is the SQLite half. Since #672 PostgreSQL binds one ARRAY per column, so a
        # chunk carries 8 parameters whatever its row count and the cap never binds there:
        # the same call is ONE statement.
        # ─────────────────────────────────────────────────────────────────────────────
        @testset "Bulk Update auto-chunks to respect the bind-parameter limit (#84)" begin
            pool    = PormG.config[PORMG_DB_FOLDER].connections
            limit   = PormG.QueryBuilder._backend_parameter_limit(pool)
            per_row = 8                          # 7 SET columns + the id match key
            effective = fld(limit, per_row)      # 4095 on SQLite (32766), 8191 under both PostgreSQL drivers (65535), 512 on MySQL.jl (4096)
            nrows   = effective + 1              # one row past a single capped chunk

            # No static filters ⇒ zero fixed WHERE overhead, so the effective chunk is
            # exactly fld(limit, 8) and nrows splits into precisely two chunks.
            update_df = DataFrame(
                id                 = collect(1:nrows),
                label              = ["upd-$(i)" for i in 1:nrows],
                required_parent_id = fill(1, nrows),
                optional_parent_id = fill(1, nrows),
                event_date         = fill(Date(2024, 1, 1), nrows),
                is_active          = fill(true, nrows),
                event_time         = fill(DateTime(2024, 1, 1, 0, 0, 0), nrows),
                nullable_int       = collect(1:nrows),
            )

            res = bulk_update(
                M.Bulk_update_payload_scratch.objects,
                update_df,
                columns    = ["label", "required_parent_id", "optional_parent_id",
                              "event_date", "is_active", "event_time", "nullable_int"],
                match_on   = ["id"],
                chunk_size = nrows,
                show_query = :sql,
            )

            if binds_column_arrays()
                @test res isa String       # PostgreSQL (#672): uncapped, one statement
                @test occursin("unnest(", res)
            else
                @test res isa Vector       # pre-fix returns one un-split SQL String → gate
                @test length(res) == 2     # effective rows + 1 → two capped chunks
            end
        end

        # ─────────────────────────────────────────────────────────────────────────────
        # Bulk Update: combined DateTimeField + nullable IntegerField + FK + BooleanField
        #
        # The call shape this covers:
        #   bulk_update(Model.objects, df0,
        #     columns=[..., "ended_at", "started_at", ..., "closed_automatically",
        #              "previous_owner_id", ..., "late_entry", ...],
        #     match_on=["id"], filters=["raceid" => RACE_ID]
        #   )
        # The key scenarios are:
        #   - A DateTime value lands correctly in a nullable DateTimeField column
        #   - A missing value nulls a nullable DateTimeField column
        #   - An integer value lands in a nullable IntegerField column
        #   - A missing value nulls a nullable IntegerField column
        #   - The static FK filter restricts which rows are affected
        # All four column types (DateTimeField, IntegerField, ForeignKey, BooleanField)
        # are in one single bulk_update call so a regression in parameter ordering or
        # type coercion across the combined path is detected immediately.
        # ─────────────────────────────────────────────────────────────────────────────
        @testset "Bulk Update combined DateTimeField + nullable IntegerField + FK + BooleanField" begin
            _clear_bulk_update_scratch_rows!()

            try
                required_ids, optional_ids = _seed_bulk_update_scratch_parents!(
                    ["req-combo"],
                    ["opt-combo"],
                )

                row_a = M.Bulk_update_payload_scratch.objects.create(
                    "label"              => "combo-a",
                    "required_parent_id" => required_ids["req-combo"],
                    "optional_parent_id" => optional_ids["opt-combo"],
                    "event_date"         => Date(2024, 1, 1),
                    "is_active"          => false,
                    "event_time"         => nothing,
                    "nullable_int"       => nothing,
                )
                row_b = M.Bulk_update_payload_scratch.objects.create(
                    "label"              => "combo-b",
                    "required_parent_id" => required_ids["req-combo"],
                    "optional_parent_id" => nothing,
                    "event_date"         => Date(2024, 1, 2),
                    "is_active"          => true,
                    "event_time"         => DateTime(2024, 1, 2, 8, 0, 0),
                    "nullable_int"       => 99,
                )

                # row_a: fill in event_time and nullable_int from null
                # row_b: null out event_time and nullable_int, swap is_active
                update_df = DataFrame(
                    id           = [row_a[:id], row_b[:id]],
                    event_time   = Any[DateTime(2024, 6, 15, 12, 0, 0), missing],
                    nullable_int = Any[42, missing],
                    is_active    = [true, false],
                )

                # Static filter "label__@in" acts as the raceid equivalent:
                # it must restrict the UPDATE to only the combo rows even though the
                # DataFrame IDs would uniquely identify them on their own.
                bulk_update(
                    M.Bulk_update_payload_scratch.objects,
                    update_df,
                    columns = ["event_time", "nullable_int", "is_active"],
                    match_on = ["id"],
                    filters = ["label__@in" => ["combo-a", "combo-b"]],
                )

                persisted = M.Bulk_update_payload_scratch.objects.order_by("id").list()
                by_id = Dict(row[:id] => row for row in persisted)

                # row_a assertions
                pa = by_id[row_a[:id]]
                @test _bulk_update_scratch_to_bool(pa[:is_active]) == true
                @test _bulk_update_scratch_to_bool(pa[:nullable_int] !== nothing && !ismissing(pa[:nullable_int])) == true
                @test pa[:nullable_int] == 42
                # Accept DateTime, ZonedDateTime, or ISO 8601 string from adapter.
                # We only depend on Dates (in scope via common_setup), so we
                # normalise to a plain DateTime by converting via string parsing.
                stored_a = pa[:event_time]
                normalized_a = if stored_a isa DateTime
                    stored_a
                elseif stored_a isa AbstractString
                    DateTime(stored_a[1:19])
                else
                    # ZonedDateTime or similar — convert through string ISO 8601 representation
                    DateTime(string(stored_a)[1:19])
                end
                @test normalized_a == DateTime(2024, 6, 15, 12, 0, 0)

                # row_b assertions — both datetime and int must be null
                pb = by_id[row_b[:id]]
                @test _bulk_update_scratch_to_bool(pb[:is_active]) == false
                @test pb[:nullable_int] === nothing || ismissing(pb[:nullable_int])
                @test pb[:event_time] === nothing || ismissing(pb[:event_time])

            finally
                _clear_bulk_update_scratch_rows!()
            end
        end


# ─────────────────────────────────────────────────────────────────────────────
# JSONField Updates
#
# Field_validation_scratch.payload is a JSONField(null=true). This testset
# verifies that:
#   1. A null payload can be updated to a full JSON object
#   2. A subsequent update fully replaces the stored object (no partial merge)
#   3. A payload can be set back to null
#
# JSON is serialised to a string before passing to update() because both
# PostgreSQL (jsonb) and SQLite (TEXT) accept a JSON string as the wire format.
# ─────────────────────────────────────────────────────────────────────────────
@testset "JSONField Updates" begin
    slug     = "json-update-9901"
    uuid_val = string(uuid4())

    M.Field_validation_scratch.objects.filter("slug" => slug).exists() &&
        M.Field_validation_scratch.objects.filter("slug" => slug).delete()

    try
        # Insert with null payload — the field is nullable so this must succeed.
        result = M.Field_validation_scratch.objects.create(
            "uuid_token"    => uuid_val,
            "canonical_url" => "https://example.com/f1/json-update",
            "slug"          => slug
        )
        @test result[:payload] === nothing || ismissing(result[:payload])

        # Update 1: null → dict (serialised as a JSON string)
        first_payload = Dict("race" => "Monaco GP", "year" => 2024)
        M.Field_validation_scratch.objects.filter("slug" => slug).update(
            "payload" => JSON.json(first_payload)
        )
        row1 = M.Field_validation_scratch.objects.filter(
            "slug" => slug
        ).values(
            "payload"
        ).list() |> first
        # Adapters may return the JSON as a Dict (PostgreSQL jsonb) or a String (SQLite TEXT).
        stored1 = row1[:payload] isa AbstractDict ?
                      row1[:payload] :
                      JSON.parse(string(row1[:payload]))
        @test stored1["race"] == "Monaco GP"
        @test stored1["year"] == 2024

        # Update 2: replace with a completely different dict — must be a full replacement.
        # The key "year" that existed in the first payload must NOT survive.
        second_payload = Dict("race" => "Silverstone", "lap" => 52)
        M.Field_validation_scratch.objects.filter("slug" => slug).update(
            "payload" => JSON.json(second_payload)
        )
        row2 = M.Field_validation_scratch.objects.filter(
            "slug" => slug
        ).values(
            "payload"
        ).list() |> first
        stored2 = row2[:payload] isa AbstractDict ?
                      row2[:payload] :
                      JSON.parse(string(row2[:payload]))
        @test stored2["race"] == "Silverstone"
        @test stored2["lap"]  == 52
        @test !haskey(stored2, "year")  # evicted by full replacement — not a merge

        # Update 3: dict → null
        M.Field_validation_scratch.objects.filter("slug" => slug).update("payload" => nothing)
        row3 = M.Field_validation_scratch.objects.filter(
            "slug" => slug
        ).values(
            "payload"
        ).list() |> first
        @test row3[:payload] === nothing || ismissing(row3[:payload])

    finally
        M.Field_validation_scratch.objects.filter("slug" => slug).exists() &&
            M.Field_validation_scratch.objects.filter("slug" => slug).delete()
    end
end


# ─────────────────────────────────────────────────────────────────────────────
# Bulk Update Constraint: JOINs Rejected
#
# execution_bulk.jl line 744 explicitly throws when the source query already
# has JOIN conditions attached. This is the correct limitation: the VALUES (…)
# bulk approach generates its own CTE/subquery and cannot also carry an outer
# JOIN that was baked into the query object.
#
# The test documents this guard so a silent regression cannot slip through.
# If PormG ever lifts the restriction, this test will fail and the developer
# will know to update both the guard and this test.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Bulk Update Constraint: JOINs Rejected" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
    M.Just_a_test_deletion.objects.create("name" => "join-guard-row", "test_result" => 1, "test_result_set_default" => nothing)

    df = M.Just_a_test_deletion.objects.order_by("id") |> DataFrame
    df[1, :name] = "should-not-land"

    err = try
      # The JOIN-producing predicate has to be passed through the bulk_update
      # filters= API because bulk_update clears any pre-applied query filters
      # before rebuilding its instruction object.
      bulk_update(
        M.Just_a_test_deletion.objects,
        df,
        columns=["name"],
        match_on=["id"],
        filters=["test_result__positionorder" => 1]
      )
        nothing
    catch e
        e
    end

    # The guard must have fired — error must be non-null.
    @test err !== nothing
    # The error message must mention "join" (case-insensitive) so the caller
    # understands why the operation was rejected rather than seeing a cryptic failure.
    @test occursin("join", lowercase(string(err)))

    # The row must NOT have been mutated during the failed attempt.
    row = M.Just_a_test_deletion.objects.filter("name" => "join-guard-row").list() |> first
    @test row[:name] == "join-guard-row"

    M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
end


# ─────────────────────────────────────────────────────────────────────────────
# Decimal Precision in F-expressions
#
# Django_contract_scratch.price is a DecimalField(max_digits=10, decimal_places=2),
# which maps to NUMERIC(10,2) on both PostgreSQL and SQLite.
#
# Assigning an expression to it means the value rounded to 2 places (#1279). PostgreSQL's
# column rounds it; SQLite's keeps every digit of its double arithmetic (`1.10 - 1` is
# stored as 0.10000000000000009 and read back as a Float64), so SQLite refuses any
# expression that can carry more places, `F("price") * 2` included — it is exact only
# because doubling a float is. `Round(expr, 2)` stores the same Decimal on both engines.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Decimal Precision in F-expressions (#1279)" begin
    # What: an expression update into a 2-place DecimalField. PostgreSQL rounds it on assignment
    # (`SET "price" = ("price" * $1)`); SQLite refuses it with a QueryBuildError naming
    # `Round(x, 2)` and leaves the row alone; `Round(F("price") * 2, 2)` and `Round(F("price") / 3, 2)`
    # store the same Decimal on both. Why: before #1279 SQLite stored `F("price") / 3` as
    # 0.3333333333333333, so a filter on "0.33" matched the row on PostgreSQL and missed it on SQLite.
    label = "decimal-f-expr-9902"
    q() = M.Django_contract_scratch.objects.filter("label" => label)
    price() = (q().values("price").list() |> first)[:price]
    reset!(start) = (q().exists() && q().delete(); M.Django_contract_scratch.objects.create("label" => label, "price" => start))
    # The refusal on SQLite, or `nothing` where the update ran.
    attempt(expr) = try q().update("price" => expr); nothing catch e; e end

    reset!("0")
    try
        for (start, expr, rounded) in (("10.50", F("price") * 2, "21"), ("1.00", F("price") / 3, "0.33"),
                                       ("1.10", F("price") - 1, "0.1"))
            reset!(start)
            err = attempt(expr)
            rounds_on_write = () -> begin   # the column rounds the value to 2 places
                @test err === nothing
                @test price() == Decimals.decimal(rounded)
            end
            by_engine(
                postgres = rounds_on_write, mysql = rounds_on_write,
                sqlite = () -> begin
                    @test err isa PormG.QueryBuildError
                    msg = replace(sprint(showerror, err), r"\e\[[0-9;]*m" => "")
                    @test occursin("so PormG refuses it on SQLite (#1279)", msg)
                    @test occursin("Round(x, 2)", msg)
                    @test price() == Decimals.decimal(start)   # nothing was written
                end)()
        end

        # PostgreSQL's column, and MySQL's, rounded `1.00 / 3` to the scale, so the row matches "0.33".
        reset!("1.00")
        matches_rounded = () -> begin
            q().update("price" => F("price") / 3)
            @test price() == Decimals.decimal("0.33")
            @test q().filter("price" => "0.33").count() == 1
        end
        by_engine(postgres = matches_rounded, mysql = matches_rounded, sqlite = () -> nothing)()

        # The explicit spelling stores the same Decimal on every engine.
        for (start, expr, expected) in (("10.50", Round(F("price") * 2, 2), "21"),
                                        ("1.00", Round(F("price") / 3, 2), "0.33"))
            reset!(start)
            q().update("price" => expr)
            stored = price()
            @test stored isa Decimals.Decimal
            @test stored == Decimals.decimal(expected)
            @test q().filter("price" => expected).count() == 1
        end

    finally
        M.Django_contract_scratch.objects.filter("label" => label).exists() &&
            M.Django_contract_scratch.objects.filter("label" => label).delete()
    end
end

@testset "A date column written into a DecimalField is refused on every engine (#1297)" begin
    # What: `update("price" => F("event_date"))` raises QueryBuildError before any SQL on every
    # engine, naming the date and the field, and the row keeps its price. Why: SQLite stored the
    # date's text in the NUMERIC column, and PostgreSQL failed only at execute (no assignment cast
    # from `date` to `numeric`); the call means nothing on either.
    label = "decimal-non-number-1297"
    q() = M.Django_contract_scratch.objects.filter("label" => label)
    q().exists() && q().delete()
    M.Django_contract_scratch.objects.create("label" => label, "price" => "1.50", "event_date" => Date(2024, 3, 2))
    try
        err = try q().update("price" => F("event_date")); nothing catch e; e end
        @test err isa PormG.QueryBuildError
        msg = replace(sprint(showerror, err), r"\e\[[0-9;]*m" => "")
        @test occursin("writes `event_date`, which is a date, into the DecimalField `price`", msg)
        @test occursin("(#1297)", msg)
        @test (q().values("price").list() |> first)[:price] == Decimals.decimal("1.50")
    finally
        q().exists() && q().delete()
    end
end

@testset "A float written to a DecimalField is found by a filter on the same float" begin
    # What: 0.1, 2.67 and `1.1f0` written to `price`, a DecimalField(max_digits = 10, decimal_places = 2), then a filter on
    # the same value, alone, in an `@in` list beside an integer, and on a `Max` alias; and 0.1 beside the text "0.10".
    # Expected: each finds its row on every engine, and the column holds the decimal the float spells. SQL: `"price" = $1`
    # with the text `0.1`. Why: the filter bound `0.10000000000000001`, which PostgreSQL and MySQL compare exactly with a
    # numeric, so it found nothing.
    label = "decimal-float-text"
    q() = M.Django_contract_scratch.objects.filter("label" => label)
    q().exists() && q().delete()
    try
        for (value, spelled) in ((0.1, "0.1"), (2.67, "2.67"), (1.1f0, "1.1"), (Float16(0.5), "0.5"))
            M.Django_contract_scratch.objects.create("label" => label, "price" => value)
            @test q().filter("price" => value).count() == 1
            @test q().filter("price" => spelled).count() == 1
            @test q().filter("price__@in" => Any[value, 7]).count() == 1
            @test length(q().values("label", "top" => Max("price")).filter("top" => value).list()) == 1
            @test (q().values("price").list() |> first)[:price] == Decimals.decimal(spelled)
            q().delete()
        end
    finally
        q().exists() && q().delete()
    end
end

@testset "An expression too wide for its DecimalField raises 22003 on every engine and writes nothing (#1330)" begin
    # What: `update("price" => Round(F("price") * 100_000_000, 2))` over 10.50 (1050000000.00, ten digits
    # before the point of a DecimalField(10, 2)) raises StatementError with sqlstate 22003 on every
    # engine, and the row keeps 10.50; `Round(F("price") * 1000, 2)` stores 10500.00. Expected SQL,
    # PostgreSQL: `SET "price" = ROUND((("Tb"."price" * $2::bigint))::numeric, $3::integer)`, the column
    # refusing the value; MySQL: no guard either, its strict sql_mode refusing it (measured: SQLSTATE 22003);
    # SQLite: `SET "price" = CASE WHEN abs(CAST(replace(printf('%.14e', ROUND(…)), 'Inf', '9e999') AS REAL))
    # < 99999999.995 THEN ROUND(…) ELSE abs(… - 1) END`. Why: SQLite stored the value, and every later read
    # of the row raised 22003 (#1110).
    label = "decimal-width-1330"
    q() = M.Django_contract_scratch.objects.filter("label" => label)
    price() = (q().values("price").list() |> first)[:price]
    q().exists() && q().delete()
    M.Django_contract_scratch.objects.create("label" => label, "price" => "10.50")
    try
        err = try q().update("price" => Round(F("price") * 100_000_000, 2)); nothing catch e; e end
        @test err isa PormG.StatementError && err.sqlstate == "22003"
        @test price() == Decimals.decimal("10.50")   # nothing was written
        @test q().update("price" => Round(F("price") * 1000, 2)) == 1
        @test price() == Decimals.decimal("10500")
    finally
        q().exists() && q().delete()
    end
end

@testset "update writes Value, a joined column and a Subquery into a number field (#1320)" begin
    # What: on result 1, `update("grid" => Value(3))` stores 3; through
    # `cjoin_on("Driver", alias = "d", …)`, `update("grid" => Joined("d", "driverid"))` stores the
    # driver's id (`SET "grid" = "d"."driverid"`, UPDATE … FROM); `update("grid" => Subquery(…))`
    # stores the driver's count of standings rows (`SET "grid" = (SELECT COUNT(…) … WHERE
    # "R1"."driverid" = "Tb"."driverid")`); and `Joined("d", "dob")` (a date) is refused with #1297's
    # QueryBuildError and writes nothing. Why: before #1320 the three raised InvalidValueError from
    # the number field's literal check, even with a number to write.
    q() = M.Result.objects.filter("resultid" => 1)
    grid() = (q().values("grid").list() |> first)[:grid]
    start = grid()
    driver = (q().values("driverid").list() |> first)[:driverid]
    joined() = (j = q(); j.cjoin_on("Driver", alias = "d", on = [Joined("d", "driverid") == F("driverid")]); j)
    try
        q().update("grid" => Value(3))
        @test grid() == 3

        joined().update("grid" => Joined("d", "driverid"))
        @test grid() == driver

        standings = M.Driver_standings.objects
        standings.filter("driverid" => OuterRef("driverid"))
        standings.values("total" => Count("driverstandingsid"))
        q().update("grid" => Subquery(standings))
        @test grid() == M.Driver_standings.objects.filter("driverid" => driver).count()

        q().update("grid" => start)
        err = try joined().update("grid" => Joined("d", "dob")); nothing catch e; e end
        @test err isa PormG.QueryBuildError
        msg = replace(sprint(showerror, err), r"\e\[[0-9;]*m" => "")
        @test occursin("which is a date, into the IntegerField `grid`", msg)
        @test occursin("(#1297)", msg)
        @test grid() == start
    finally
        q().update("grid" => start)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Pagination guard on update():
# Standard SQL UPDATE does not natively support LIMIT, OFFSET, or ORDER BY.
# If a user chains any of these before calling .update(), PormG must throw
# an ArgumentError before touching the database, so a developer never
# accidentally mutates all matching rows when they intended to update only N.
# ─────────────────────────────────────────────────────────────────────────────
@testset "update() rejects limit, offset, and order_by" begin
    # Minimal setup: one row is enough; the guard fires before SQL is sent.
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
    M.Just_a_test_deletion.objects.create("name" => "guard-row", "test_result" => 1, "test_result_set_default" => nothing)

    base = M.Just_a_test_deletion.objects

    # limit() must be rejected
    err_limit = try
        base.filter("test_result__@gt" => 0).limit(1).update("name" => "should-not-land")
        nothing
    catch e
        e
    end
    @test err_limit isa PormGError
    @test occursin("limit", lowercase(sprint(showerror, err_limit)))

    # offset() must be rejected
    err_offset = try
        base.filter("test_result__@gt" => 0).offset(1).update("name" => "should-not-land")
        nothing
    catch e
        e
    end
    @test err_offset isa PormGError
    @test occursin("offset", lowercase(sprint(showerror, err_offset)))

    # order_by() must be rejected
    err_order = try
        base.filter("test_result__@gt" => 0).order_by("id").update("name" => "should-not-land")
        nothing
    catch e
        e
    end
    @test err_order isa PormGError
    @test occursin("order_by", lowercase(sprint(showerror, err_order)))

    # Verify no mutations slipped through despite the guard being in the execution path.
    @test M.Just_a_test_deletion.objects.filter("name" => "guard-row").count() == 1

    M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
end

# ─────────────────────────────────────────────────────────────────────────────
# Bulk Update: empty DataFrame is a no-op, not an error
#
# The production call site may legitimately produce an empty DataFrame (e.g.
# after filtering a CSV with no matching rows). The implementation must log a
# warning and return nothing without touching the database.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Bulk Update empty DataFrame is a no-op" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
    M.Just_a_test_deletion.objects.create("name" => "no-op-sentinel", "test_result" => 1, "test_result_set_default" => nothing)

    # Build a zero-row DataFrame that still has the right column schema.
    # This can happen naturally when a read query returns no results.
    empty_df = M.Just_a_test_deletion.objects.filter("test_result" => 99999) |> DataFrame
    @test size(empty_df, 1) == 0

    result = bulk_update(
        M.Just_a_test_deletion.objects,
        empty_df,
        columns = ["name"],
        match_on = ["id"],
    )

    # The empty path must not raise, and reports zero rows in the executed shape (#670).
    @test result == (count = 0, rows = nothing)

    # The sentinel row must be completely unaffected.
    sentinel = M.Just_a_test_deletion.objects.filter("name" => "no-op-sentinel").list() |> first
    @test sentinel[:name] == "no-op-sentinel"

    M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
end

# ─────────────────────────────────────────────────────────────────────────────
# Bulk Update: match_on omitted auto-detects the model primary key
#
# When no match_on= is passed, the implementation falls back to the model's
# primary key field(s) and infers row identity from them. This is the simplest
# caller shape. DataFrame columns are matched exactly (case-sensitive), so the
# read-back frame's lowercase "id"/"name" resolve directly against the model fields.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Bulk Update auto-PK filter inference (PK fallback)" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all=true)

    M.Just_a_test_deletion.objects.create("name" => "auto-pk-a", "test_result" => 1, "test_result_set_default" => nothing)
    M.Just_a_test_deletion.objects.create("name" => "auto-pk-b", "test_result" => 2, "test_result_set_default" => nothing)

    # Read back so we have real PKs in the DataFrame. Its columns are the model's
    # lowercase field names, which bulk_update matches exactly.
    df = M.Just_a_test_deletion.objects.order_by("id") |> DataFrame
    df[1, "name"] = "auto-pk-a-updated"
    df[2, "name"] = "auto-pk-b-updated"

    # No match_on= argument: the ORM must discover "id" as the PK automatically.
    bulk_update(
        M.Just_a_test_deletion.objects,
        df,
        columns = ["name"],
    )

    rows = M.Just_a_test_deletion.objects.order_by("id").list()
    @test rows[1][:name] == "auto-pk-a-updated"
    @test rows[2][:name] == "auto-pk-b-updated"

    M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
end

# ─────────────────────────────────────────────────────────────────────────────
# Bulk Update: column matching is case-sensitive (and the rename! migration fixes it)
#
# A DataFrame whose columns differ only in case from the model fields (e.g. a
# camelCase source renamed to ID/NAME) no longer folds: bulk_update raises a
# case-mismatch ArgumentError and leaves the database untouched. Applying the
# documented `rename!(df, lowercase.(names(df)))` one-liner makes the same call
# succeed end to end with explicit columns= and match_on=.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Bulk Update column matching is case-sensitive (migration)" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all=true)

    M.Just_a_test_deletion.objects.create("name" => "ci-filter-a", "test_result" => 1, "test_result_set_default" => nothing)
    M.Just_a_test_deletion.objects.create("name" => "ci-filter-b", "test_result" => 2, "test_result_set_default" => nothing)

    df = M.Just_a_test_deletion.objects.order_by("id") |> DataFrame
    rename!(df, "id" => "ID", "name" => "NAME")    # simulate a mixed-case source frame
    df[1, "NAME"] = "ci-filter-a-updated"
    df[2, "NAME"] = "ci-filter-b-updated"

    # Upper-case columns differ only in case from "name"/"id": hard error, no DB write.
    err = try
        bulk_update(
            M.Just_a_test_deletion.objects,
            df,
            columns = ["name"],
            match_on = ["id"],
        )
        nothing
    catch e
        e
    end
    @test err isa PormGError
    @test occursin("case", lowercase(sprint(showerror, err)))

    # The failed call must not have touched the database.
    untouched = M.Just_a_test_deletion.objects.order_by("id").list()
    @test untouched[1][:name] == "ci-filter-a"
    @test untouched[2][:name] == "ci-filter-b"

    # The documented fix: normalize headers to the model's lowercase fields.
    rename!(df, lowercase.(names(df)))
    bulk_update(
        M.Just_a_test_deletion.objects,
        df,
        columns = ["name"],
        match_on = ["id"],
    )

    rows = M.Just_a_test_deletion.objects.order_by("id").list()
    @test rows[1][:name] == "ci-filter-a-updated"
    @test rows[2][:name] == "ci-filter-b-updated"

    M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
end

# ─────────────────────────────────────────────────────────────────────────────
# Bulk Update: missing DataFrame columns fail with clear caller-facing errors
#
# Both error branches are important in practice:
#   1. explicit match_on=["id"] but the DF has no id column
#   2. match_on omitted, so PK inference runs, but the DF still has no id column
# Neither path should touch the database.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Bulk Update missing filter and PK columns error clearly" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
    M.Just_a_test_deletion.objects.create("name" => "missing-col-sentinel", "test_result" => 7, "test_result_set_default" => nothing)

    try
        missing_filter_df = DataFrame(name = ["should-not-land"])
        err_filter = try
            bulk_update(
                M.Just_a_test_deletion.objects,
                missing_filter_df,
                columns = ["name"],
                match_on = ["id"],
            )
            nothing
        catch e
            e
        end

        @test err_filter isa PormGError
        @test occursin("match_on column", lowercase(sprint(showerror, err_filter)))
        @test occursin("id", lowercase(sprint(showerror, err_filter)))

        missing_pk_df = DataFrame(name = ["should-not-land-either"])
        err_pk = try
            bulk_update(
                M.Just_a_test_deletion.objects,
                missing_pk_df,
                columns = ["name"],
            )
            nothing
        catch e
            e
        end

        @test err_pk isa PormGError
        @test occursin("primary key column", lowercase(sprint(showerror, err_pk)))
        @test occursin("id", lowercase(sprint(showerror, err_pk)))

        sentinel = M.Just_a_test_deletion.objects.filter("test_result" => 7).list() |> first
        @test sentinel[:name] == "missing-col-sentinel"
    finally
        M.Just_a_test_deletion.objects.exists() &&
            M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Bulk Update: the handler's filters are kept, AND'd with filters= (#665)
# A handler filter is the statement's scope, like update() and delete(). A handler whose predicate
# matches nothing therefore updates nothing — before #665 it was cleared and rows 2 and 3 were
# updated (this testset used to pin that, and was rewritten on purpose). A handler scoped to rows
# 2 and 3, combined with a filters= predicate, updates only the rows satisfying both, and the
# handler reads the same afterwards.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Bulk Update keeps the handler's filters and leaves the handler untouched" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all=true)

    try
        M.Just_a_test_deletion.objects.create("name" => "scope-a", "test_result" => 1, "test_result_set_default" => nothing)
        M.Just_a_test_deletion.objects.create("name" => "scope-b", "test_result" => 2, "test_result_set_default" => nothing)
        M.Just_a_test_deletion.objects.create("name" => "scope-c", "test_result" => 3, "test_result_set_default" => nothing)

        df = M.Just_a_test_deletion.objects.order_by("id") |> DataFrame
        df.name .= ["scope-a-updated", "scope-b-updated", "scope-c-updated"]

        # A predicate that matches nothing scopes the update to nothing.
        no_match = M.Just_a_test_deletion.objects
        no_match.filter("name" => "definitely-no-match")
        none_matched = bulk_update(no_match, df, columns = ["name"], match_on = ["id"],
            filters = ["test_result__@in" => [2, 3]])
        # The zero-match outcome #670 exists for: before it, this looked the same as success.
        @test none_matched == (count = 0, rows = nothing)
        rows = M.Just_a_test_deletion.objects.order_by("test_result").list()
        @test [r[:name] for r in rows] == ["scope-a", "scope-b", "scope-c"]

        # Handler scope (rows 2 and 3) AND filters= (row 2): only row 2 satisfies both.
        scoped = M.Just_a_test_deletion.objects
        scoped.filter("test_result__@gte" => 2)
        one_matched = bulk_update(scoped, df, columns = ["name"], match_on = ["id"],
            filters = ["test_result" => 2])
        @test one_matched.count == 1   # three frame rows, one inside both scopes
        rows = M.Just_a_test_deletion.objects.order_by("test_result").list()
        @test [r[:name] for r in rows] == ["scope-a", "scope-b-updated", "scope-c"]

        # The handler kept its own scope (rows 2 and 3). Before #665 it came back carrying
        # filters= instead (row 2 only), so this count is 1 on the old code.
        @test scoped.count() == 2
    finally
        M.Just_a_test_deletion.objects.exists() &&
            M.Just_a_test_deletion.objects.delete(allow_delete_all=true)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Bulk Update never mutates the caller's DataFrame (#132)
#
# The pipeline works on a zero-copy wrapper (shared column vectors), so ORM-side
# auto-population is invisible to the caller — unconditionally, with no copy= knob.
# Use the Django_contract_scratch model here because updated_at has auto_now=true,
# so _prepare_bulk_df! injects an updated_at column during bulk_update: if the
# working frame leaked, the caller's df would gain that column. Column-vector
# identity is pinned too: a write-through into a shared vector would keep the
# vector identical but change its values, so we assert both `===` and equality.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Bulk Update never mutates the caller DataFrame (#132)" begin
    safe_label = "no-mutation-9903"

    M.Django_contract_scratch.objects.filter("label" => safe_label).exists() &&
        M.Django_contract_scratch.objects.filter("label" => safe_label).delete()

    try
        safe_row = M.Django_contract_scratch.objects.create("label" => safe_label, "price" => "10.50")
        df_safe = DataFrame(id = [safe_row[:id]], price = ["11.50"])
        @test !("updated_at" in names(df_safe))
        cols_before  = names(df_safe)
        id_vec       = df_safe[!, "id"]
        price_vec    = df_safe[!, "price"]
        id_before    = copy(id_vec)
        price_before = copy(price_vec)

        bulk_update(
            M.Django_contract_scratch.objects,
            df_safe,
            columns = ["price"],
            match_on = ["id"],
        )

        # Caller df untouched: same column set, same vector objects, same values.
        @test names(df_safe) == cols_before
        @test !("updated_at" in names(df_safe))
        @test df_safe[!, "id"] === id_vec
        @test df_safe[!, "price"] === price_vec
        @test id_vec == id_before
        @test price_vec == price_before

        # …while the UPDATE itself went through, including the auto_now injection.
        safe_persisted = M.Django_contract_scratch.objects.filter("label" => safe_label).values("price", "updated_at").list() |> first
        @test parse(Float64, string(safe_persisted[:price])) == 11.5
        @test !(safe_persisted[:updated_at] === nothing || ismissing(safe_persisted[:updated_at]))

    finally
        M.Django_contract_scratch.objects.filter("label" => safe_label).exists() &&
            M.Django_contract_scratch.objects.filter("label" => safe_label).delete()
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Bulk Update: show_query inspection modes work on the scratch FK model
#
# The :dict, :sql, and :params modes must return structured results without
# hitting the database — the same contract as single update(show_query=...).
# The multi-chunk :dict path (length(results) > 1) must return a Vector while
# the single-chunk path returns the Dict directly.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Bulk Update show_query inspection modes" begin
    _clear_bulk_update_scratch_rows!()

    try
        required_ids, optional_ids = _seed_bulk_update_scratch_parents!(
            ["insp-req"],
            ["insp-opt"],
        )

        rows = [
            M.Bulk_update_payload_scratch.objects.create(
                "label"              => "insp-$(i)",
                "required_parent_id" => required_ids["insp-req"],
                "optional_parent_id" => optional_ids["insp-opt"],
                "event_date"         => Date(2025, 1, i),
                "is_active"          => false,
            )
            for i in 1:3
        ]

        df = DataFrame(
            id    = [r[:id] for r in rows],
            label = ["insp-$(i)-dry" for i in 1:3],
        )

        # ── :dict mode — single chunk (chunk_size=1000 > 3 rows) ─────────────
        result_dict = bulk_update(
            M.Bulk_update_payload_scratch.objects,
            df,
            columns    = ["label"],
            match_on    = ["id"],
            show_query = :dict,
        )
        # Single chunk → direct Dict, not Vector{Dict}
        @test result_dict isa Dict
        @test result_dict[:operation] == :update
        @test occursin("update", lowercase(result_dict[:sql_text]))

        # ── :inspection mode — alias of :dict with the same metadata contract ─
        inspection_result = bulk_update(
            M.Bulk_update_payload_scratch.objects,
            df,
            columns    = ["label"],
            match_on    = ["id"],
            show_query = :inspection,
        )
        @test inspection_result isa Dict
        @test inspection_result[:operation] == :update
        @test occursin("update", lowercase(inspection_result[:sql_text]))

        # DB must be untouched — labels still "insp-N" not "insp-N-dry"
        live = M.Bulk_update_payload_scratch.objects.order_by("id").list()
        @test [row[:label] for row in live] == ["insp-$(i)" for i in eachindex(live)]

        # ── :dict mode — multi-chunk path returns Vector ──────────────────────
        result_vec = bulk_update(
            M.Bulk_update_payload_scratch.objects,
            df,
            columns    = ["label"],
            match_on    = ["id"],
            show_query = :dict,
            chunk_size = 1,   # forces 3 separate chunks → Vector of 3 dicts
        )
        @test result_vec isa Vector
        @test length(result_vec) == 3
        @test all(chunk_result -> chunk_result isa Dict && chunk_result[:operation] == :update, result_vec)

        # ── :sql mode ─────────────────────────────────────────────────────────
        sql_result = bulk_update(
            M.Bulk_update_payload_scratch.objects,
            df,
            columns    = ["label"],
            match_on    = ["id"],
            show_query = :sql,
        )
        @test sql_result isa String
        @test occursin("update", lowercase(sql_result))

        # ── :params mode ──────────────────────────────────────────────────────
        params_result = bulk_update(
            M.Bulk_update_payload_scratch.objects,
            df,
            columns    = ["label"],
            match_on    = ["id"],
            show_query = :params,
        )
        @test params_result isa Vector
        # Parameters must include the label values and the id values: one per cell on SQLite,
        # one array per column on PostgreSQL (#672) — the labels, then the match-key ids.
        if binds_column_arrays()
            @test length(params_result) == 2
            @test params_result[1] == ["insp-$(i)-dry" for i in 1:3]
            @test params_result[2] == [r[:id] for r in rows]
        else
            @test length(params_result) >= length(rows)
        end

        # ── :none mode — build the statement, return nothing, execute nothing ─
        none_result = bulk_update(
            M.Bulk_update_payload_scratch.objects,
            df,
            columns    = ["label"],
            match_on    = ["id"],
            show_query = :none,
        )
        @test isnothing(none_result)

        # Final sanity: no inspection call wrote to the DB.
        live_final = M.Bulk_update_payload_scratch.objects.order_by("id").list()
        @test [row[:label] for row in live_final] == ["insp-$(i)" for i in eachindex(live_final)]

    finally
        _clear_bulk_update_scratch_rows!()
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Bulk Update: all-missing optional FK column writes NULL to every row
#
# When an entire column in the update DataFrame is `missing`, the ORM must
# write NULL for every row rather than skipping the column or erroring.
# This closes a gap left by the zero-valued FK test where only one row was
# given a bad value; here all rows receive `missing` for the nullable column.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Bulk Update all-missing optional FK column nulls every row" begin
    _clear_bulk_update_scratch_rows!()

    try
        required_ids, optional_ids = _seed_bulk_update_scratch_parents!(
            ["null-req-a", "null-req-b"],
            ["null-opt-a", "null-opt-b"],
        )

        seeded = [
            M.Bulk_update_payload_scratch.objects.create(
                "label"              => "null-col-$(i)",
                "required_parent_id" => required_ids["null-req-a"],
                "optional_parent_id" => optional_ids["null-opt-a"],
                "event_date"         => Date(2025, 6, i),
                "is_active"          => true,
            )
            for i in 1:3
        ]

        # All rows carry missing for optional_parent_id — the entire column is NULL.
        df = DataFrame(
            id                 = [r[:id] for r in seeded],
            optional_parent_id = [missing, missing, missing],
        )

        bulk_update(
            M.Bulk_update_payload_scratch.objects,
            df,
            columns = ["optional_parent_id"],
            match_on = ["id"],
        )

        persisted = M.Bulk_update_payload_scratch.objects.order_by("id").list()
        @test all(row -> row[:optional_parent_id] === nothing || ismissing(row[:optional_parent_id]), persisted)
        @test all(row -> row[:required_parent_id] == required_ids["null-req-a"], persisted)
        @test all(row -> _bulk_update_scratch_to_bool(row[:is_active]) == true, persisted)

    finally
        _clear_bulk_update_scratch_rows!()
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Update guards: distinct() and group_by()
#
# update() must reject queries that have distinct() or group_by() set because
# those clauses collapse the result set, making the UPDATE target ambiguous.
# ─────────────────────────────────────────────────────────────────────────────
@testset "UPDATE: Guard rejects distinct()" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

    M.Just_a_test_deletion.objects.create("name" => "distinct-upd", "test_result" => 1)
    M.Just_a_test_deletion.objects.create("name" => "distinct-upd", "test_result" => 2)

    try
        err = try
            M.Just_a_test_deletion.objects.
                filter("name" => "distinct-upd").
                distinct().
                update("name" => "should-not-happen")
            nothing
        catch e
            e
        end
        @test err isa PormGError
        @test occursin("distinct", lowercase(sprint(showerror, err)))

        # Verify no rows were mutated.
        @test M.Just_a_test_deletion.objects.filter("name" => "distinct-upd").count() == 2
    finally
        M.Just_a_test_deletion.objects.exists() &&
            M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    end
end

@testset "UPDATE: Guard rejects group_by()" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

    M.Just_a_test_deletion.objects.create("name" => "group-upd", "test_result" => 1)
    M.Just_a_test_deletion.objects.create("name" => "group-upd", "test_result" => 2)

    try
        q = M.Just_a_test_deletion.objects.
            filter("name" => "group-upd").
            values("name" => Count("id"))
        err = try
            q.update("name" => "should-not-happen")
            nothing
        catch e
            e
        end
        @test err isa PormGError
        @test occursin("group", lowercase(sprint(showerror, err)))

        # Verify no rows were mutated.
        @test M.Just_a_test_deletion.objects.filter("name" => "group-upd").count() == 2
    finally
        M.Just_a_test_deletion.objects.exists() &&
            M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Update return value: affected row count
#
# update() now returns an Int with the number of matched rows (Django
# semantics). Both PostgreSQL and SQLite should return the count of rows
# matching the WHERE clause, even when the new value equals the old value.
# ─────────────────────────────────────────────────────────────────────────────
@testset "UPDATE: Returns affected row count" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

    M.Just_a_test_deletion.objects.create("name" => "count-ret", "test_result" => 1)
    M.Just_a_test_deletion.objects.create("name" => "count-ret", "test_result" => 2)
    M.Just_a_test_deletion.objects.create("name" => "count-ret", "test_result" => 3)

    try
        # Update all 3 rows — should return 3.
        n = M.Just_a_test_deletion.objects.
            filter("name" => "count-ret").
            update("name" => "count-ret-updated")
        @test n isa Integer
        @test n == 3

        # Update a single row — should return 1.
        n2 = M.Just_a_test_deletion.objects.
            filter("test_result" => 1).
            update("name" => "count-ret-single")
        @test n2 == 1

        # Verify data integrity after the updates.
        @test M.Just_a_test_deletion.objects.filter("name" => "count-ret-single").count() == 1
        @test M.Just_a_test_deletion.objects.filter("name" => "count-ret-updated").count() == 2
    finally
        M.Just_a_test_deletion.objects.exists() &&
            M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    end
end

@testset "UPDATE: Returns 0 when no rows match" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

    M.Just_a_test_deletion.objects.create("name" => "zero-ret", "test_result" => 1)

    try
        # Filter for a non-existent value — should return 0.
        n = M.Just_a_test_deletion.objects.
            filter("name" => "this-name-does-not-exist").
            update("name" => "should-not-happen")
        @test n isa Integer
        @test n == 0

        # Original row must be untouched.
        @test M.Just_a_test_deletion.objects.filter("name" => "zero-ret").count() == 1
    finally
        M.Just_a_test_deletion.objects.exists() &&
            M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# UPDATE: a values() projection is ignored, and a filter on its alias is refused (#668)
# update() used to build the handler with its projection. A binding entry (`Value(5)`,
# `F("id") * 2`) bound its operand ahead of SET and WHERE, so on SQLite the statement wrote the
# projection's value into `name` and matched `test_result` against the new name — zero rows, no
# error — and on PostgreSQL the surplus parameter was rejected. A filter on the alias was dropped,
# widening the UPDATE. Asserted by reading the rows back: the returned count alone cannot tell a
# misbind from a miss.
# ─────────────────────────────────────────────────────────────────────────────
@testset "UPDATE: values() projection is ignored and its alias filter refused (#668)" begin
    M.Just_a_test_deletion.objects.exists() &&
        M.Just_a_test_deletion.objects.delete(allow_delete_all = true)

    M.Just_a_test_deletion.objects.create("name" => "proj-a", "test_result" => 1)
    M.Just_a_test_deletion.objects.create("name" => "proj-b", "test_result" => 2)
    M.Just_a_test_deletion.objects.create("name" => "proj-c", "test_result" => 3)
    proj_names() = [r[:name] for r in M.Just_a_test_deletion.objects.order_by("test_result").list()]

    try
        # A bound literal in the projection: only the test_result = 2 row is renamed.
        q = M.Just_a_test_deletion.objects.filter("test_result" => 2)
        q.values("name", "bonus" => Value(5))
        @test q.update("name" => "proj-b-updated") == 1
        @test proj_names() == ["proj-a", "proj-b-updated", "proj-c"]

        # An F expression with a bound operand: same contract.
        q = M.Just_a_test_deletion.objects.filter("test_result" => 3)
        q.values("id", "double_id" => F("id") * 2)
        @test q.update("name" => "proj-c-updated") == 1
        @test proj_names() == ["proj-a", "proj-b-updated", "proj-c-updated"]

        # A filter on the alias is refused before any SQL is sent: no row changes.
        q = M.Just_a_test_deletion.objects.filter("test_result__@gte" => 1)
        q.values("id", "double_id" => F("id") * 2)
        q.filter("double_id__@gt" => 0)
        @test_throws PormG.UnsafeMutationError q.update("name" => "proj-widened")
        @test proj_names() == ["proj-a", "proj-b-updated", "proj-c-updated"]
    finally
        M.Just_a_test_deletion.objects.exists() &&
            M.Just_a_test_deletion.objects.delete(allow_delete_all = true)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# #379 — a match_on key reads the CALLER's column, not PormG's injected fill
#
# `bulk_update` resolved a merge key mapping-first, and since #335 PormG's own auto-populated
# values also write that mapping. So a key naming a field `columns=` left out of scope — here
# `updated_at`, which is `auto_now` — bound a timestamp minted microseconds earlier instead of
# the caller's same-named column. The UPDATE matched ZERO rows and returned success: no warning,
# no error, no rows changed. This is the user-visible half of that defect, and the only assertion
# that can see it is one that reads the row back and finds it unchanged.
#
# `Django_contract_scratch` already carries `updated_at = DateTimeField(auto_now = true)` in BOTH
# fixture modules, so this needs no schema change and no migration churn.
#
# The merge key is the value the database itself returned for the seeded row, fed back verbatim.
# That is what keeps the test off the PG-microseconds-vs-SQLite-text fault line: the round-trip is
# exact by construction rather than by a format assumption either backend has to honour.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#379: bulk_update match_on uses the caller's column, not the auto_now fill" begin
    # Scoped to the "i379-" prefix so this cannot disturb any other file's rows. `filter`
    # accumulates onto the handler, so build a fresh one per call (same reason as the #331 purge).
    purge = () -> begin
        q = M.Django_contract_scratch.objects
        q.filter("label__@startswith" => "i379-")
        q.exists() && q.delete()
    end
    # Backend-agnostic decimal read-back: PostgreSQL hands back a Decimal, SQLite text.
    as_number = raw -> parse(Float64, string(raw))

    purge()

    try
        # Two rows, so the merge key has to be SELECTIVE rather than merely non-empty. The sleep
        # separates their auto_now stamps: the formatter carries milliseconds, and two creates in
        # the same millisecond would give both rows the same key.
        M.Django_contract_scratch.objects.create("label" => "i379-target", "price" => "10.00")
        sleep(0.05)
        M.Django_contract_scratch.objects.create("label" => "i379-bystander", "price" => "20.00")

        seeded = M.Django_contract_scratch.objects.
            filter("label__@startswith" => "i379-").
            order_by("label").
            values("label", "updated_at", "price").
            list()
        by_label = Dict(row[:label] => row for row in seeded)
        target    = by_label["i379-target"]
        bystander = by_label["i379-bystander"]

        # A precondition, not a behavior assertion: if these ever collide the fixture needs a
        # longer gap. Stated so a failure here is read as "the seed collided", not "the fix broke".
        @test string(target[:updated_at]) != string(bystander[:updated_at])

        # The merge key is EXACTLY what the database returned for the target row. `updated_at` is
        # deliberately absent from `columns=`, which is what makes PormG inject a fill for it —
        # the whole precondition of the bug.
        update_df = DataFrame(
            new_price  = ["77.25"],
            updated_at = [target[:updated_at]],
        )

        bulk_update(
            M.Django_contract_scratch.objects, update_df,
            columns  = ["new_price" => "price"],
            match_on = ["updated_at"],
        )

        after = M.Django_contract_scratch.objects.
            filter("label__@startswith" => "i379-").
            order_by("label").
            values("label", "updated_at", "price").
            list()
        after_by_label = Dict(row[:label] => row for row in after)

        # 1. The row actually changed. Pre-#379 this was still 10.00 — the silent no-op.
        @test as_number(after_by_label["i379-target"][:price]) ≈ 77.25

        # 2. A match key is matched, never SET: `deny_fields` keeps it out of the SET clause, so
        #    the auto_now did NOT refresh on this call. (Also what makes the key stable enough to
        #    match on at all — a key that rewrote itself would be unusable.)
        @test string(after_by_label["i379-target"][:updated_at]) == string(target[:updated_at])

        # 3. The other row is untouched — the key selected one row, it did not match everything.
        @test as_number(after_by_label["i379-bystander"][:price]) ≈ 20.00
        @test string(after_by_label["i379-bystander"][:updated_at]) == string(bystander[:updated_at])
    finally
        purge()
    end
end

# The file leaves the scratch tables as it found them (#1946): the bitwise testset's row goes. At top level, so it
# runs even when that testset fails.
M.New_join_position.objects.filter("description" => "bitwise").delete()
