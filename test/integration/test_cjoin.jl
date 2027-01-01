# julia -t auto --project=test/integration test/integration/test_cjoin.jl

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end


# ─────────────────────────────────────────────────────────────────────────────
# cjoin
# Custom JOIN from an arbitrary base field to a named model.
# ─────────────────────────────────────────────────────────────────────────────
@testset "cjoin" begin
    # Shared fixture: 3 New_join_position rows pointing to Result ids 1-3.
    # Recreated at the start of this block so all inner testsets see a clean state.
    # Keep integration output quiet here; warning behavior is covered in unit tests.
    M.New_join_position.objects.delete(allow_delete_all=true, show_query=:execute)
    M.New_join_position.objects.create("result" => 1, "description" => "test 1")
    M.New_join_position.objects.create("result" => 2, "description" => "test 2")
    M.New_join_position.objects.create("result" => 3, "description" => "test 3")

    @testset "simple join: all rows returned, deep path resolved" begin
        # A cjoin with no ON filter attaches every matching joined row.
        query = M.New_join_position.objects
        query.cjoin("result" => "Result", warn=false)
        query.values("result__statusid__status", "description", "result")
        df = query |> DataFrame

        @test size(df, 1) == 3
        @test unique(df.result__statusid__status) == ["Finished"]
    end

    @testset "rejects base-model predicates in ON filters" begin
        # Predicates that belong to the calling model (New_join_position) are rejected
        # by cjoin. Allowing them would silently produce WHERE semantics, not ON semantics.
        q1 = M.New_join_position.objects
        @test_throws PormGError q1.cjoin("result" => "Result", filters=["description" => "test 1"], warn=false)

        q2 = M.New_join_position.objects
        @test_throws PormGError q2.cjoin("result" => "Result", filters=["result__description" => "test 1"], warn=false)
    end

    @testset "ON filter restricts joined rows (LEFT JOIN default)" begin
        # With resultid=1 in the ON clause only the row that joins to Result 1 gets
        # populated; the other two rows still appear with missing joined columns.
        query = M.New_join_position.objects
        query.cjoin("result" => "Result", filters=["resultid" => 1], warn=false)
        query.values("result__statusid__status", "description", "result")
        df = query |> DataFrame

        @test size(df, 1) == 3
        @test "result__statusid__status" in names(df)
        @test df[df.description.=="test 1", :result__statusid__status][1] == "Finished"
        @test df[df.description.=="test 2", :result__statusid__status][1] === missing
    end

    @testset "ON filter with table-prefixed field name" begin
        # The field may be spelled with the joined-model prefix (result__resultid)
        # and must behave identically to the short form (resultid).
        query = M.New_join_position.objects
        query.cjoin("result" => "Result", filters=["result__resultid" => 1], warn=false)
        query.values("result__statusid__status", "description", "result")
        df = query |> DataFrame

        @test size(df, 1) == 3
        @test df[df.description.=="test 1", :result__statusid__status][1] == "Finished"
        @test df[df.description.=="test 2", :result__statusid__status][1] === missing
    end

    @testset "ON filter combined with WHERE filter" begin
        # cjoin ON filter restricts which joined columns are populated;
        # .filter(...) on the main query then restricts the overall result set.
        query = M.New_join_position.objects
        query.cjoin("result" => "Result", filters=["resultid" => 1], warn=false)
        query.filter("description" => "test 1")
        query.values("result__statusid__status", "description", "result")
        df = query |> DataFrame

        @test size(df, 1) == 1
        @test df[1, :description] == "test 1"
        @test df[1, :result__statusid__status] == "Finished"
    end

    @testset "join_type INNER: only matched rows are returned" begin
        # INNER drops rows whose join partner fails the ON predicate entirely,
        # instead of keeping them with missing columns (LEFT behaviour).
        query = M.New_join_position.objects
        query.cjoin("result" => "Result", filters=["resultid" => 1], join_type="INNER", warn=false)
        query.values("result__statusid__status", "description", "result")
        df = query |> DataFrame

        @test size(df, 1) == 1
        @test df[1, :description] == "test 1"
        @test df[1, :result__statusid__status] == "Finished"
    end

    @testset "multiple ON filters + wildcard values(*)" begin
        # Multiple filters are AND-combined on the ON clause.
        # Executing a cjoin query without explicit values() must raise ArgumentError
        # to prevent DataFrames from crashing on duplicate column names.
        # The wildcard "*" shorthand selects all native columns of the main model.
        query = M.New_join_position.objects
        query.cjoin("result" => "Result", filters=["resultid" => 1, "statusid" => 1], join_type="INNER", warn=false)

        # Guard: a bare DataFrame() across a multi-table cjoin is rejected
        @test_throws PormGError query |> DataFrame

        # Wildcard selects all New_join_position columns plus the one named from Result
        query.values("*", "result__statusid")
        df = query |> DataFrame

        @test df |> nrow == 1
        @test df[1, :description] == "test 1"
        @test df[1, :result] == df[1, :result__statusid] == 1
    end

    @testset "chaining multiple cjoins on same query" begin
        # Two cjoins on the same query LEFT-join independently.
        # Parameter bucket order must be: [cjoin1 params, cjoin2 params, WHERE params].
        query = M.Result.objects
        query.cjoin("driverid" => "Driver", filters=["nationality" => "Brazilian"], warn=false)
        query.cjoin("raceid"   => "Race",   filters=["year" => 1991], warn=false)
        query.filter("positionorder" => 1)

        # Guard: missing explicit values() is rejected
        @test_throws PormGError query |> DataFrame

        query.values("*", "driverid__surname", "raceid__name")
        df = query |> DataFrame

        # LEFT-joined custom filters preserve the full winner set while only
        # populating joined columns for rows that satisfy the respective ON predicate.
        @test nrow(df) > 0
        @test any(ismissing.(df.driverid__surname))
        @test any(.!ismissing.(df.driverid__surname))
        @test any(ismissing.(df.raceid__name))
        @test any(.!ismissing.(df.raceid__name))
        @test all(df.positionorder .== 1)
    end

    @testset "Qor filter in ON clause" begin
        # cjoin filters accept Qor (OR logic), not just flat Pairs.
        # The OR is placed in the JOIN ON clause, so all base rows are preserved
        # while only drivers matching either nationality get their column populated.
        query = M.Result.objects
        query.cjoin("driverid" => "Driver",
            filters=[Qor("nationality" => "Brazilian", "nationality" => "German")],
                    warn=false)
        query.filter("positionorder" => 1)
        query.values("*", "driverid__surname", "driverid__nationality")
        df = query |> DataFrame

        # LEFT JOIN default: all winners appear
        @test nrow(df) > 0

        # Rows where the driver is Brazilian or German have their columns populated
        populated = df[.!ismissing.(df.driverid__surname), :]
        @test nrow(populated) > 0
        @test all(in.(populated.driverid__nationality, Ref(["Brazilian", "German"])))

        # At least one winner is neither Brazilian nor German → that row stays missing
        @test any(ismissing.(df.driverid__surname))
    end
end


# ─────────────────────────────────────────────────────────────────────────────
# cjoin error paths
# Guard tests: ArgumentError / throw for invalid cjoin usage patterns.
# ─────────────────────────────────────────────────────────────────────────────
@testset "cjoin error paths" begin

    @testset "cjoin duplicate join path is rejected" begin
        # cjoin stores state in q.custom_join keyed by the join path.
        # Adding the same path twice would silently overwrite the first ON filter,
        # so it is rejected with an explicit error.
        q = M.Result.objects
        q.cjoin("driverid" => "Driver", warn=false)
        @test_throws PormGError q.cjoin("driverid" => "Driver", warn=false)
    end

    @testset "cjoin to unknown model name is rejected" begin
        # A name resolves among the models the module declares (a binding or a model name, #1704);
        # one that names none is a QueryBuildError listing them, not a runtime crash.
        q = M.New_join_position.objects
        @test_throws PormGError q.cjoin("result" => "NonExistentModel")
    end

    @testset "cjoin mismatched FK target is rejected" begin
        # When the base field is already a FK (driverid → Driver), attempting to cjoin
        # it to a different model is rejected before any SQL is generated.
        q = M.Result.objects
        @test_throws PormGError q.cjoin("driverid" => "Constructor", warn=false)
    end

    @testset "cjoin_on self-join executes and correlates correctly (#45)" begin
        # End-to-end proof that an anchor-less cjoin_on self-join actually FILTERS/correlates rows
        # on a live database — not just that it renders. Self-join Result within one race to find
        # teammates (same race + same constructor, different driver). The expected pair set is
        # derived from the base data, so the assertion validates ON semantics without hard-coding.
        raceid = 841
        base = M.Result.objects.filter("raceid" => raceid).values("driverid", "constructorid") |> DataFrame

        by_constructor = Dict{Any,Vector{Any}}()
        for r in eachrow(base)
            push!(get!(by_constructor, r.constructorid, Any[]), r.driverid)
        end
        expected_pairs = 0
        drivers_with_teammate = Set{Any}()
        for (_, drivers) in by_constructor
            u = unique(drivers)
            length(u) >= 2 || continue
            expected_pairs += length(u) * (length(u) - 1)   # ordered (driver, teammate) pairs
            union!(drivers_with_teammate, u)
        end

        q = M.Result.objects
        q.cjoin_on("Result", alias = "b2", join_type = "INNER", on = [
            Q(Joined("b2", "raceid") == F("raceid"),
              Joined("b2", "constructorid") == F("constructorid"),
              Joined("b2", "driverid") != F("driverid")),
        ])
        q.filter("raceid" => raceid)
        q.values("driverid")
        got = q |> DataFrame

        # There ARE teammates in this race (guards against a vacuously-true 0 == 0).
        @test expected_pairs > 0
        # INNER self-join yields exactly one row per (driver, teammate) ordered pair.
        @test nrow(got) == expected_pairs
        # Every base driver that appears is one that genuinely has a teammate in the race.
        @test Set(got.driverid) == drivers_with_teammate
    end

    # What: `cjoin_on("driver", …)` and `cjoin("result" => "result")`, each naming a declared model by its
    #   table name rather than its binding (`Driver`, `Result`).
    # Expected: each returns the same rows as the binding spelling, on a live engine.
    # Why: until #1704 both string arms checked `isdefined` on the module first and refused the table name,
    #   though `ForeignKey("driver")` resolves it through the declared model set.
    @testset "cjoin_on / cjoin accept a declared model's table name (#1704)" begin
        rows(target) = begin
            q = M.Result.objects
            q.cjoin_on(target, alias = "d", on = [Joined("d", "driverid") == F("driverid")])
            q.filter("raceid" => 841)
            q.values("resultid", Joined("d", "surname"))
            q.order_by("resultid")
            q |> DataFrame
        end
        by_binding = rows("Driver")
        @test nrow(by_binding) > 0
        @test rows("driver") == by_binding
        @test rows(M.Driver) == by_binding

        joined(target) = begin
            q = M.New_join_position.objects
            q.cjoin("result" => target, warn = false)
            q.values("result__statusid__status", "description", "result")
            q.order_by("result")
            q |> DataFrame
        end
        by_binding = joined("Result")
        @test nrow(by_binding) == 3
        @test joined("result") == by_binding
    end

end

# ─────────────────────────────────────────────────────────────────────────────
# update() sets a column FROM a cjoin_on copy on a live engine (#174)
# The alias's ON clause joins in the correlated UPDATE … FROM's WHERE, so it must also decide WHICH
# rows are written: with `code = 'HAM'` in the ON clause only Hamilton's results in the race change,
# and with a code no driver has, none do. The write runs inside a transaction that is always rolled
# back (a sentinel exception ends it), so the shared F1 fixture is never changed.
# ─────────────────────────────────────────────────────────────────────────────
struct _Rollback174 <: Exception end

@testset "update() sets a column from a cjoin_on copy (#174)" begin
    raceid = 18
    ham = M.Result.objects.filter("raceid" => raceid, "driverid__code" => "HAM").values("resultid") |> DataFrame
    @test nrow(ham) == 1   # the scenario needs Hamilton in this race, or `n == 1` proves nothing

    upd(code) = begin
        q = M.Result.objects
        q.filter("raceid" => raceid)
        q.cjoin_on("Driver", alias = "d", on = [Joined("d", "driverid") == F("driverid"), Joined("d", "code") => code])
        q.update("positiontext" => Joined("d", "code"))
    end

    seen = Dict{Symbol,Any}()
    err = try
        PormG.run_in_transaction(PORMG_DB_FOLDER) do
            seen[:n_ham] = upd("HAM")
            seen[:n_none] = upd("XXX")
            rows = M.Result.objects.filter("raceid" => raceid).values("resultid", "positiontext") |> DataFrame
            seen[:ham_text] = only(rows[rows.resultid .== ham.resultid[1], :positiontext])
            seen[:others] = count(==("HAM"), coalesce.(rows[rows.resultid .!= ham.resultid[1], :positiontext], ""))
            throw(_Rollback174())
        end
        nothing
    catch e
        e
    end
    @test err isa _Rollback174
    @test seen[:n_ham] == 1
    @test seen[:n_none] == 0
    @test seen[:ham_text] == "HAM"
    @test seen[:others] == 0
    # Rolled back: Hamilton's row reads what it read before.
    after = M.Result.objects.filter("resultid" => ham.resultid[1]).values("positiontext") |> DataFrame
    @test after.positiontext[1] != "HAM"

    # Refused before any SQL runs: a LEFT alias, and one not proven to-one.
    left = M.Result.objects
    left.filter("raceid" => raceid)
    left.cjoin_on("Driver", alias = "d", join_type = "LEFT", on = [Joined("d", "driverid") == F("driverid")])
    left.filter(Joined("d", "code") => "HAM")   # read by a filter, or #2079 refuses it first
    @test_throws PormG.QueryBuildError left.update("positiontext" => Joined("d", "code"))
    many = M.Result.objects
    many.filter("raceid" => raceid)
    many.cjoin_on("Driver", alias = "d", on = [Joined("d", "nationality") == F("driverid__nationality")])
    @test_throws PormG.QueryBuildError many.update("positiontext" => Joined("d", "code"))
end

# ─────────────────────────────────────────────────────────────────────────────
# A LEFT cjoin_on alias named like a SET Subquery's own alias executes on a live engine (#1414)
# `update()` chose its statement by searching the SET text for `"<alias>".`, and the Subquery's own
# table renders as "R1", so a LEFT copy aliased "R1" was refused as if the SET read it (#174). The SET
# never reads the copy: the statement takes the key-selection shape, the copy's LEFT JOIN scoping the
# rows, and writes the subquery's value. Rolled back like #174's testset above.
# ─────────────────────────────────────────────────────────────────────────────
struct _Rollback1414 <: Exception end

@testset "update(): a LEFT cjoin_on alias \"R1\" beside a SET Subquery writes the subquery's value (#1414)" begin
    raceid = 18
    ham = M.Result.objects.filter("raceid" => raceid, "driverid__code" => "HAM").values("resultid") |> DataFrame
    @test nrow(ham) == 1   # Hamilton in this race, or the write below proves nothing
    before = only(M.Result.objects.filter("resultid" => ham.resultid[1]).values("positiontext") |> DataFrame).positiontext
    @test !isequal(before, "HAM")   # or writing "HAM" proves nothing either

    code = M.Driver.objects
    code.filter("driverid" => OuterRef("driverid"))
    code.values("code")
    code.limit(1)

    seen = Dict{Symbol,Any}()
    err = try
        PormG.run_in_transaction(PORMG_DB_FOLDER) do
            q = M.Result.objects
            q.filter("resultid" => ham.resultid[1])
            q.cjoin_on("Driver", alias = "R1", join_type = "LEFT", on = [Joined("R1", "driverid") == F("driverid")])
            q.filter(Joined("R1", "code") => "HAM")   # a LEFT copy that no filter reads is refused (#2079)
            seen[:n] = q.update("positiontext" => Subquery(code))
            seen[:text] = only(M.Result.objects.filter("resultid" => ham.resultid[1]).values("positiontext") |> DataFrame).positiontext
            throw(_Rollback1414())
        end
        nothing
    catch e
        e
    end
    @test err isa _Rollback1414
    @test seen[:n] == 1
    @test seen[:text] == "HAM"
    # Rolled back: Hamilton's row reads what it read before.
    after = only(M.Result.objects.filter("resultid" => ham.resultid[1]).values("positiontext") |> DataFrame).positiontext
    @test isequal(after, before)
end

# ─────────────────────────────────────────────────────────────────────────────
# A cjoin_on alias equal to a ForeignKey field name executes on a live engine (#484)
# Top-level rather than inside "cjoin error paths" above: this executes a query, it does not assert
# a refusal. (The sibling `cjoin_on self-join` testset sits in that block for historical reasons and
# is left where it is — moving someone else's test is not this change's business.)
# ─────────────────────────────────────────────────────────────────────────────
@testset "a cjoin_on alias equal to a ForeignKey field name executes (#484)" begin
    # The user-visible half of #484 — the half a rendering test cannot show. `driverid` is both
    # a ForeignKey on Result and, here, the alias of a joined copy of Driver. Before the fix the
    # alias was absorbed by the ForeignKey's join whenever the FK path was ALSO traversed: its
    # own join was never emitted, and the statement referenced the range variable `driverid`
    # without declaring it. Measured by executing that exact statement on both engines:
    # PostgreSQL answers `UndefinedTable: missing FROM-clause entry for table "driverid"` and
    # SQLite `no such column: driverid.surname`. So this testset did not merely assert the wrong
    # rows before — it could not run at all, on either engine.
    #
    # The root-cause coverage (which join carries which predicate, and in which order the two
    # were declared) is `test/unit/test_relation_alias_namespace.jl`; this asserts only that the
    # statement is valid on a live engine and that the two relations agree row for row.
    raceid = 841
    q = M.Result.objects
    q.cjoin_on("Driver", alias = "driverid",
               on = [Joined("driverid", "driverid") == F("driverid")])
    q.filter("raceid" => raceid)
    q.values("driverid__surname", "who" => Joined("driverid", "surname"))
    got = q |> DataFrame

    # The joined copy is keyed on the same driver, so it neither multiplies nor drops rows.
    base_n = nrow(M.Result.objects.filter("raceid" => raceid).values("resultid") |> DataFrame)
    @test base_n > 0                       # guards against a vacuous 0 == 0
    @test nrow(got) == base_n
    # The ForeignKey path and the joined copy resolve to the SAME driver on every row.
    @test got.driverid__surname == got.who

    # Equal columns alone cannot tell coexistence from SHADOWING — if both projections collapsed
    # onto one relation they would also be equal. So assert the statement the engine accepted
    # actually declares two range variables: the caller's alias, and a generated one for the
    # ForeignKey's own join. `q |> DataFrame` deepcopies before building, so `q` is untouched and
    # this renders the same statement that just executed.
    #
    # The regex keys on the ALIAS because both joins target the same table. It cannot stray into the
    # SELECT list: PormG renders a projection alias with lowercase `as` and a join alias with
    # uppercase `AS`, so `AS "` appears only in join clauses.
    sql = q.list(show_query = :sql)
    @test occursin(engine_sql("AS \"driverid\""), sql)          # the joined copy, under the declared alias
    Q = engine_quote()
    @test occursin(Regex("JOIN\\s+$(Q)driver$(Q)\\s+AS\\s+$(Q)(?!driverid$(Q))"), sql)  # …and the FK's, generated
    @test length(collect(eachmatch(r"\bJOIN\b", sql))) == 2
end

# ─────────────────────────────────────────────────────────────────────────────
# cjoin ON filters at two join depths bind the right values (#421)
# `build_row_join_sql_text` bound ON conditions in `row_join` order (Phase 1) but emitted them in
# relocated order (Phase 1b/2). PostgreSQL was unaffected — `$N` numbering travels with the text —
# while SQLite flattens the `:join` bucket positionally, so the two conditions swapped values.
#
# The failure was at EXECUTION and completely silent: SQLite is dynamically typed, so binding
# "Italy" into `year` and 2009 into `country` raises nothing. It just matches no row. A caller sees
# an empty result and concludes there were no Italian races that season.
#
# This runs on BOTH engines on purpose. `db_2` is the control that was always correct, and the two
# must agree — which is the assertion that would have caught the divergence in the first place.
#
# #973 refused the original shape — `circuitid__country` inside the race cjoin's filters reaches past
# the hop — so the circuit predicate is written on its own hop, `on("raceid__circuitid", …)`, INNER so it
# restricts rows the way the cjoin's did. Declared FIRST, the original bug's order.
# Rendering/bucket coverage is in `test/unit/test_order_by_joins.jl` and
# `test/unit/test_alignment_sqlite.jl`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "cjoin ON filters across two join depths bind correctly (#421)" begin
    @test_throws FilterError M.Result.objects.cjoin("raceid" => "Race", join_type = "INNER",
        filters = ["circuitid__country" => "Italy", "year" => 2009], warn = false)

    # The circuit predicate on its own hop, declared before the race cjoin. INNER on both, so each ON
    # predicate actually restricts the returned rows.
    deep_first = M.Result.objects
    deep_first.values("resultid")
    deep_first.on("raceid__circuitid", "country" => "Italy", join_type = "INNER")
    deep_first.cjoin("raceid" => "Race", join_type = "INNER", filters = ["year" => 2009], warn = false)
    got = Set((deep_first |> DataFrame).resultid)

    # Oracle: the same restriction written as WHERE predicates, which never relocate and so were
    # never affected. Comparing against a live query rather than a hardcoded count keeps this
    # independent of exactly how many Italian races the fixture holds.
    oracle = M.Result.objects
    oracle.values("resultid")
    oracle.filter("raceid__circuitid__country" => "Italy", "raceid__year" => 2009)
    expected = Set((oracle |> DataFrame).resultid)

    # Guard against a vacuously-true Set() == Set(): pre-fix the cjoin returned EMPTY on SQLite,
    # which would match an empty oracle without either being right.
    @test !isempty(expected)
    @test got == expected

    # Control: the same two predicates declared the other way round — the same rows.
    shallow_first = M.Result.objects
    shallow_first.values("resultid")
    shallow_first.cjoin("raceid" => "Race", join_type = "INNER", filters = ["year" => 2009], warn = false)
    shallow_first.on("raceid__circuitid", "country" => "Italy", join_type = "INNER")
    @test Set((shallow_first |> DataFrame).resultid) == expected

    # A fragment can bind more than one value: `@in` over three countries beside a single-valued
    # `year` makes the split 3-and-1, so a fix that moved only the first value of a run would still
    # pass everything above. The set must widen to exactly the three countries' 2009 races.
    multi = M.Result.objects
    multi.values("resultid")
    multi.on("raceid__circuitid", "country__@in" => ["Italy", "Monaco", "Brazil"], join_type = "INNER")
    multi.cjoin("raceid" => "Race", join_type = "INNER", filters = ["year" => 2009], warn = false)
    multi_oracle = M.Result.objects
    multi_oracle.values("resultid")
    multi_oracle.filter("raceid__circuitid__country__@in" => ["Italy", "Monaco", "Brazil"],
                        "raceid__year" => 2009)
    multi_expected = Set((multi_oracle |> DataFrame).resultid)

    @test length(multi_expected) > length(expected)   # the wider filter really is wider
    @test Set((multi |> DataFrame).resultid) == multi_expected
end

# The file leaves the scratch table as it found it (#1946): the three rows its fixture created go. At top level, so
# it runs even when a testset above fails.
M.New_join_position.objects.filter("description__@in" => ["test 1", "test 2", "test 3"]).delete()
