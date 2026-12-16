# test/integration/test_sql_functions.jl
# This test file validates SQL functions (aggregates, string, math, logic) and filter modifiers.
# Each test set explains the expected SQL and the logic being tested.

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
import TimeZones  # #955: the UTC instant behind a `start_at`, and its São Paulo wall clock

@testset "Aggregate Functions" begin
    # Logic: Test basic aggregates (Sum, Avg, Count, Max, Min).
    # Why: Core ORM functionality for data analysis.
    q = M.Result.objects
    q.values(
        "total_results" => Count("resultid"),
        "max_points"    => Max("points"),
        "min_points"    => Min("points"),
        "sum_points"    => Sum("points"),
        "avg_points"    => Avg("points")
    )
    q.filter("raceid" => 1) # Australian GP
    df = q |> DataFrame

    q |> show_query  # For debugging
    
    @test df[1, :total_results] > 0
    @test df[1, :max_points] >= 10.0
    @test df[1, :sum_points] > 0
end

@testset "Function Calls" begin
    # Logic: Test functions that require explicit function syntax (string, logic, extremes).
    # Why: These functions provide more control and clarity.
    q = M.Driver.objects
    q.values(
        "driverid",
        "forename",
        "lower_name"   => Lower("forename"),
        "upper_name"   => Upper("surname"),
        "name_len"     => Length("forename"),
        "trimmed_code" => Trim("code"),
        "ltrimmed"     => LTrim(Value("  test")),
        "rtrimmed"     => RTrim(Value("test  ")),
        "replace_val"  => Replace("nationality", "British", "UK"),
        "coalesce_val" => Coalesce(Value(nothing), "forename", Value("N/A")),
        "nullif_val"   => NullIf("forename", Value("Lewis")),
        "round_val"    => Round(Value(10.556), 3),
        "round_def"    => Round(Value(10.5)),
        "abs_val"      => Abs(Value(-10.5)),
        "max_val"      => Greatest("driverid", Value(100), Value(50)),
        "min_val"      => Least("driverid", Value(10))
    )
    q.filter("driverid" => 1)
    df = q |> DataFrame
    
    @test df[1, :lower_name] == "lewis"
    @test df[1, :upper_name] == "HAMILTON"
    @test df[1, :name_len] == 5
    @test df[1, :trimmed_code] == "HAM"
    @test df[1, :ltrimmed] == "test"
    @test df[1, :rtrimmed] == "test"
    @test df[1, :replace_val] == "UK"
    @test df[1, :coalesce_val] == "Lewis"
    @test df[1, :nullif_val] === missing || df[1, :nullif_val] === nothing
    @test Float64(df[1, :round_val]) == 10.556
    @test df[1, :round_def] == 11.0 # SQLite ROUND(10.5) is 11.0
    @test df[1, :abs_val] == 10.5
    @test df[1, :max_val] == 100
    @test df[1, :min_val] == 1
end

# ─────────────────────────────────────────────────────────────────────────────
# LPad/RPad: string padding on a real engine (#122)
# PostgreSQL renders its own LPAD/RPAD; SQLite calls the `pormg_lpad`/`pormg_rpad` functions the
# extension registers on every connection, so this is the run that proves the registration reaches
# a pooled connection. Then the issue's statement: zero-fill an integer into a text column with one
# UPDATE, inside a transaction that is rolled back so the shared fixture keeps "HAM".
# ─────────────────────────────────────────────────────────────────────────────
struct _Lpad122Rollback <: Exception end   # top level: Julia rejects a `struct` inside `@testset`
@testset "LPad/RPad (#122)" begin
    q = M.Driver.objects
    q.filter("driverid__@in" => [1, 20])
    q.values("driverid",
             "car"  => LPad(Cast("number", "text"), 3, "0"),   # 44 → "044", 5 → "005"
             "code" => RPad("code", 5, "."),                    # "HAM" → "HAM.."
             "cut"  => LPad("surname", 3, "*"),                 # longer than 3: cut to "Ham"
             "pad"  => LPad("code", 7, "xy"))                   # a fill that repeats and is cut
    q.order_by("driverid")
    rows = q.list(:dict)
    @test [r[:car] for r in rows] == ["044", "005"]
    @test rows[1][:code] == "HAM.."
    @test rows[1][:cut] == "Ham"
    @test rows[1][:pad] == "xyxyHAM"

    # The update, rolled back by the sentinel thrown at the end of the block.
    try
        PormG.run_in_transaction(PORMG_DB_FOLDER) do
            M.Driver.objects.filter("driverid" => 1).update("code" => LPad(Cast("number", "text"), 3, "0"))
            @test only(M.Driver.objects.filter("driverid" => 1).values("code").list(:dict))[:code] == "044"
            throw(_Lpad122Rollback())
        end
    catch e
        e isa _Lpad122Rollback || rethrow()
    end
    @test only(M.Driver.objects.filter("driverid" => 1).values("code").list(:dict))[:code] == "HAM"
end

# ─────────────────────────────────────────────────────────────────────────────
# Substr: part of a string on a real engine (#1332)
# `SUBSTR(x, pos[, len])` on every engine, `pos`/`len` bound (cast to `integer` on PostgreSQL). The
# rows the engines agree on: a length given, the length omitted, a position past the end (`""`), a
# NULL operand (NULL). Then a filter against a column and a `cjoin_on` condition over `Joined(...)`,
# each checked against a set computed in Julia from the fetched columns, and the update the issue
# asks for, rolled back so the shared fixture keeps its codes.
# Why: before #1332 a string prefix needed raw SQL, and a misbound position is a silent wrong value.
# ─────────────────────────────────────────────────────────────────────────────
struct _Substr1332Rollback <: Exception end   # top level: Julia rejects a `struct` inside `@testset`
@testset "Substr (#1332)" begin
    q = M.Driver.objects
    q.filter("driverid__@in" => [1, 2])   # Hamilton (number 44), Heidfeld (no number)
    q.values("driverid",
             "first3" => Substr("surname", 1, 3),
             "rest"   => Substr("surname", 4),
             "past"   => Substr("surname", 50, 2),
             "num"    => Substr(Cast("number", "text"), 1, 1))
    q.order_by("driverid")
    rows = q.list(:dict)
    @test [r[:first3] for r in rows] == ["Ham", "Hei"]
    @test [r[:rest] for r in rows] == ["ilton", "dfeld"]
    @test [r[:past] for r in rows] == ["", ""]
    @test rows[1][:num] == "4"
    @test rows[2][:num] === missing || rows[2][:num] === nothing   # NULL in, NULL out

    # A filter against a column. SQLite's UPPER changes ASCII letters only, so the oracle reads the
    # drivers whose first three letters are ASCII, where every engine agrees.
    everyone = M.Driver.objects.values("driverid", "surname", "code").list(:dict)
    ascii3 = Set(r[:driverid] for r in everyone if isascii(first(r[:surname], 3)))
    oracle = Set(r[:driverid] for r in everyone if r[:driverid] in ascii3 && r[:code] isa AbstractString &&
                 uppercase(first(r[:surname], 3)) == r[:code])
    matched = Set(r[:driverid] for r in
                  M.Driver.objects.filter(Upper(Substr("surname", 1, 3)) == F("code")).values("driverid").list(:dict))
    @test !isempty(oracle)
    @test intersect(matched, ascii3) == oracle

    # Two prefixes compared, the issue's first example: drivers whose forename and surname start with
    # the same letter, through an alias and a filter pair (the `==` spelling is #1514's, below).
    # Equality of one character each: every engine agrees, accented letters included.
    same = M.Driver.objects
    same.values("driverid", "initial" => Substr("forename", 1, 1))
    same.filter("initial" => Substr("surname", 1, 1))
    names = M.Driver.objects.values("driverid", "forename", "surname").list(:dict)
    initials = Set(r[:driverid] for r in names if first(r[:forename], 1) == first(r[:surname], 1))
    @test !isempty(initials)
    @test Set(r[:driverid] for r in same.list(:dict)) == initials

    # A `cjoin_on` condition over a joined copy: the results of drivers whose surname starts "Ham".
    j = M.Result.objects
    j.cjoin_on("Driver", alias = "d",
               on = [Joined("d", "driverid") == F("driverid"), Substr(Joined("d", "surname"), 1, 3) == "Ham"])
    j.values("resultid", "rest" => Substr(Joined("d", "surname"), 4))
    joined = j.list(:dict)
    surnames = M.Result.objects.values("resultid", "driverid__surname").list(:dict)
    @test Set(r[:resultid] for r in joined) ==
          Set(r[:resultid] for r in surnames if startswith(r[:driverid__surname], "Ham"))
    @test all(r -> r[:rest] in ("ilton", "pshire"), joined)   # Hamilton, Hampshire

    # The update, rolled back by the sentinel thrown at the end of the block.
    try
        PormG.run_in_transaction(PORMG_DB_FOLDER) do
            M.Driver.objects.filter("driverid" => 2).update("code" => Upper(Substr("surname", 2, 3)))
            @test only(M.Driver.objects.filter("driverid" => 2).values("code").list(:dict))[:code] == "EID"
            throw(_Substr1332Rollback())
        end
    catch e
        e isa _Substr1332Rollback || rethrow()
    end
    @test only(M.Driver.objects.filter("driverid" => 2).values("code").list(:dict))[:code] == "HEI"
end

# ─────────────────────────────────────────────────────────────────────────────
# A function on the right of a comparison operator, on a real engine (#1514)
# `Substr("forename", 1, 1) == Substr("surname", 1, 1)`, `Lower("forename") == Lower("surname")` and
# `F("points") > Coalesce("grid", 0)` raised `QueryBuildError` before #1514. Expected: each returns the
# rows a set computed in Julia from the fetched columns names, and the same rows as its filter-pair
# spelling; a function on the right of a `cjoin_on` condition joins the rows it names.
# Why: the two spellings of one comparison must not build in one and raise in the other, and a
# misbound or mis-sided operand is a silent wrong row.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a function on the right of a comparison operator (#1514)" begin
    names = M.Driver.objects.values("driverid", "forename", "surname").list(:dict)
    ids(q) = Set(r[:driverid] for r in q.values("driverid").list(:dict))
    initials = Set(r[:driverid] for r in names if first(r[:forename], 1) == first(r[:surname], 1))
    @test !isempty(initials)
    @test ids(M.Driver.objects.filter(Substr("forename", 1, 1) == Substr("surname", 1, 1))) == initials
    # ASCII names only for `Lower`: SQLite lowers ASCII letters only, where every engine agrees.
    ascii = Set(r[:driverid] for r in names if isascii(r[:forename]) && isascii(r[:surname]))
    same = Set(r[:driverid] for r in names if r[:driverid] in ascii && lowercase(r[:forename]) == lowercase(r[:surname]))
    @test intersect(ids(M.Driver.objects.filter(Lower("forename") == Lower("surname"))), ascii) == same

    # Hamilton's results: points above the grid slot (0 when there is none), against the pair spelling.
    hamilton() = (q = M.Result.objects; q.filter("driverid" => 1); q)
    rows = hamilton().values("resultid", "points", "grid").list(:dict)
    above = Set(r[:resultid] for r in rows if r[:points] !== missing && r[:points] !== nothing &&
                r[:points] > something(coalesce(r[:grid], 0), 0))
    @test !isempty(above)
    resultids(q) = Set(r[:resultid] for r in q.values("resultid").list(:dict))
    @test resultids((q = hamilton(); q.filter(F("points") > Coalesce("grid", 0)); q)) == above
    @test resultids((q = hamilton(); q.filter("points__@gt" => Coalesce("grid", 0)); q)) == above

    # A function on the right of a `cjoin_on` condition naming the BASE row: the joined driver's surname
    # length (8, "Hamilton") against the result's own grid slot. An INNER join keeps the results whose
    # grid is below 8 (0 when there is none), so the base row's column is the one compared.
    j = hamilton()
    j.cjoin_on("Driver", alias = "d",
               on = [Joined("d", "driverid") == F("driverid"), Length(Joined("d", "surname")) > Coalesce("grid", 0)])
    j.values("resultid", "s" => Joined("d", "surname"))
    joined = j.list(:dict)
    below8 = Set(r[:resultid] for r in rows if something(coalesce(r[:grid], 0), 0) < 8)
    @test !isempty(below8) && length(below8) < length(rows)
    @test Set(r[:resultid] for r in joined) == below8
    @test all(r -> r[:s] == "Hamilton", joined)
end

@testset "Range Filter Modifier" begin
    # Logic: Test the "__range" modifier which translates to SQL "BETWEEN".
    # Expected SQL: SELECT ... FROM ... WHERE "driverid" BETWEEN 1 AND 5
    # Why: Essential for filtering results within a specific span (dates or IDs).
    
    # Test with Vector
    q1 = M.Driver.objects.filter("driverid__@range" => [1, 5]).order_by("driverid")
    df1 = q1 |> DataFrame
    @test size(df1, 1) == 5
    @test df1[1, :driverid] == 1
    @test df1[5, :driverid] == 5

    # Test with Tuple
    q2 = M.Driver.objects.filter("driverid__@range" => (10, 15)).order_by("driverid")
    df2 = q2 |> DataFrame
    @test size(df2, 1) == 6
    @test df2[1, :driverid] == 10
end

@testset "Greatest and Least" begin
    # Logic: Test variadic functions that pick extremes from multiple columns/values.
    # Why: In Julia, Vector invariance requires special handling in the ORM's type system.
    q = M.Driver.objects
    q.values(
        "driver_id" => "driverid",
        "max_val" => Greatest("driverid", Value(100), Value(50)),
        "min_val" => Least("driverid", Value(100), Value(50))
    )
    q.filter("driverid" => 1)
    df = q |> DataFrame
    @test df[1, :max_val] == 100
    @test df[1, :min_val] == 1
end

# ─────────────────────────────────────────────────────────────────────────────
# Greatest/Least skip a NULL argument on both engines (#844)
# PostgreSQL's GREATEST/LEAST ignore NULLs; SQLite rendered MAX(a, b)/MIN(a, b), which return NULL
# when any argument is NULL. Race 1000 (2018 Hungarian GP) has a `date` and no practice dates, so
# it was `missing` on SQLite and the race date on PostgreSQL. Race 1100 has every date and is the
# control: no NULL, so the answer was always the same. Both practice dates NULL gives NULL.
# The values read back as `Date` on both engines (#824).
# ─────────────────────────────────────────────────────────────────────────────
@testset "Greatest/Least skip NULL arguments (#844)" begin
    rows = M.Race.objects.filter("raceid__@in" => [1000, 1100]).values(
        "raceid",
        "g"  => Greatest("date", "fp1_date"),
        "l"  => Least("date", "fp1_date"),
        "g3" => Greatest("fp1_date", "date", "fp2_date"),
        "gn" => Greatest("fp1_date", "fp2_date")
    ).order_by("raceid").list(:dict)

    hungary, australia = rows
    # The issue's case: the NULL `fp1_date` is skipped, so both functions give the race date.
    @test isequal(hungary[:g], Date(2018, 7, 29))
    @test isequal(hungary[:l], Date(2018, 7, 29))
    # Three operands, two of them NULL, and the NULLs lead: still the race date.
    @test isequal(hungary[:g3], Date(2018, 7, 29))
    # Every argument NULL: NULL, as on PostgreSQL.
    @test ismissing(hungary[:gn])

    # The control: race 1100 has a Friday practice (31 March 2023) and a Sunday race (2 April).
    @test australia[:g] == Date(2023, 4, 2)
    @test australia[:l] == Date(2023, 3, 31)
    @test australia[:gn] == Date(2023, 3, 31)
end

# ─────────────────────────────────────────────────────────────────────────────
# A transform in a function's string operand (#843)
# `Coalesce("fp1_date", "start_at__@date")` used to crash the build ("does not have a 'how'
# property"): the string operand was wrapped so the `@date` transform was never resolved. Race 1000
# has no `fp1_date`, so Coalesce falls through to the start timestamp's date. `Mod` over `@year`
# is the numeric transform in the same seam: 2018 mod 4.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Transform in a function's string operand (#843)" begin
    row = M.Race.objects.filter("raceid" => 1000).values(
        "c" => Coalesce("fp1_date", "start_at__@date"),
        "m" => Mod("start_at__@year", 4)
    ).list(:dict) |> only
    @test row[:c] == Date(2018, 7, 29)
    @test row[:m] == 2
end

# ─────────────────────────────────────────────────────────────────────────────
# A transform in a function, in every position a function can sit (#863)
# The same `start_at__@…` operands as #843, outside `values(...)`: a filter's right-hand side, a
# Case branch, F arithmetic and a window partition each crashed the build before #863. Expected
# values come from the plain columns of race 1000 (2018 German GP: no `fp1_date`), not from the
# expressions under test.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Transform in a function, every position (#863)" begin
    plain = M.Race.objects.filter("raceid" => 1000).values("raceid", "date", "start_at").list(:dict) |> only
    start_year = year(plain[:start_at])

    # A filter's right-hand side: race date against Coalesce(fp1_date, start_at's date).
    got = M.Race.objects.filter("raceid" => 1000, "date" => Coalesce("fp1_date", "start_at__@date")).
        values("raceid").list(:dict)
    @test [r[:raceid] for r in got] == (plain[:date] == Date(plain[:start_at]) ? [1000] : Int[])
    @test !isempty(got)

    row = M.Race.objects.filter("raceid" => 1000).values(
        # A Case branch, F arithmetic and a window partition over the same transform.
        "case_m" => Case([When("raceid" => 1000, then = Mod("start_at__@year", 4))], default = -1),
        "plus" => F("raceid") + Coalesce("start_at__@year", 0),
        "rk" => Rank(over = WindowOver(partition_by = [Coalesce("start_at__@year", 0)], order_by = ["raceid"]))
    ).list(:dict) |> only
    @test row[:case_m] == mod(start_year, 4)
    @test row[:plus] == 1000 + start_year
    @test row[:rk] == 1
end

# ─────────────────────────────────────────────────────────────────────────────
# Literals that SQLite used to bind as a serialized BLOB (#721)
# A date literal, a narrow integer and a projected `Value(Date)` must behave identically on both
# engines. Before #721 a date literal was refused as a function operand (#705's stop-gap, since
# `Value` bound it as a serialized BLOB on SQLite), and the `Int16` filter bound a BLOB that matched
# no seeded (INTEGER) row. The projection
# case is parity only: SQLite.jl deserialized the BLOB back into a `Date`, so it guards the typed
# read-back, not the original bug. Expected values are computed in Julia from the plain column.
# `Date(string(x)[1:10])` absorbs the one intended difference: a function result is a `Date` on
# PostgreSQL and ISO text on SQLite.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Date and narrow-integer literals (#721)" begin
    cutoff = Date(2020, 8, 1)
    plain = M.Race.objects
    plain.filter("year" => 2020)
    plain.values("raceid", "date")
    plain.order_by("raceid")
    races = plain.list()
    @test !isempty(races)

    # Greatest over a date column and a date literal: the later of the two, per race.
    q = M.Race.objects
    q.filter("year" => 2020)
    q.values("raceid", "later" => Greatest("date", cutoff))
    q.order_by("raceid")
    got = [Date(string(r[:later])[1:10]) for r in q.list()]
    @test got == [max(Date(string(r[:date])[1:10]), cutoff) for r in races]
    # Not a vacuous comparison: the season straddles the cutoff, so both arms are taken.
    @test any(r -> Date(string(r[:date])[1:10]) < cutoff, races)
    @test any(r -> Date(string(r[:date])[1:10]) > cutoff, races)

    # A narrow-integer filter finds the same rows as the Int64 one.
    q16 = M.Race.objects
    q16.filter("year" => Int16(2020))
    q16.values("raceid")
    q16.order_by("raceid")
    @test [r[:raceid] for r in q16.list()] == [r[:raceid] for r in races]

    # A projected date literal reads back as a `Date` on both engines.
    qv = M.Race.objects
    qv.filter("raceid" => races[1][:raceid])
    qv.values("raceid", "d" => Value(cutoff))
    row = only(qv.list())
    @test row[:d] == cutoff
    @test row[:d] isa Date
end

@testset "Mathematical Functions" begin
    # Logic: Validates math operations like floor, ceil, power, and sqrt.
    # Why: For PostgreSQL, we must ensure inputs are cast to ::numeric to match function signatures.
    q = M.Driver.objects
    q.values(
        "floor_val" => Floor(Value(10.7)),
        "ceil_val"  => Ceil(Value(10.2)),
        "sqrt_val"  => Round(Sqrt(Value(16.0))),
        "power_val" => Power(Value(2), Value(3)),
        "mod_val"   => Mod(Value(10), Value(3)),
        "abs_val"   => Abs(Value(-5.5)),
        "exp_val"   => Exp(Value(1.0)),
        "ln_val"    => Round(Ln(Value(2.71828)))
    )
    q.filter("driverid" => 1)
    df = q |> DataFrame
    
    @test df[1, :floor_val] == 10.0
    @test df[1, :ceil_val] == 11.0
    @test df[1, :sqrt_val] == 4.0
    @test df[1, :power_val] == 8.0
    @test df[1, :mod_val] == 1.0
    @test df[1, :abs_val] == 5.5
    @test Float64(df[1, :exp_val]) ≈ ℯ atol=1e-9
    @test df[1, :ln_val] == 1.0
end

@testset "Conditional & Case Functions" begin
    # Logic: Test Case/When logic for conditional SQL expressions.
    # Why: Allows complex logic to be executed on the database side.
    q = M.Driver.objects
    q.values(
        "driverid",
        "category" => Case([
            When(("driverid__@lte" => 5), then = Value("Top 5")),
            When(("driverid__@range" => [6, 10]), then = Value("6-10"))
        ], default = Value("Other"))
    )
    q.filter("driverid__@lte" => 15)
    q.order_by("driverid")
    df = q |> DataFrame

    insp = q |> inspect_query
    # @info insp[:sql_text]
    # Parameter order is PormG's, the same on every engine (#1179: this ran on SQLite only).
    @test insp[:parameters] == Any[5, "Top 5", 6, 10, "6-10", "Other", 15]
    
    @test df[1, :category] == "Top 5"
    @test df[6, :category] == "6-10"
    @test df[11, :category] == "Other"
end

@testset "Casting & Concatenation" begin
    # Logic: Test explicit type casting and string concatenation.
    # Why: Useful for formatting output data for reports.
    q = M.Driver.objects
    q.values(
        "full_info" => Concat([
            "forename", 
            Value(" "), 
            "surname", 
            Value(" ("), 
            Cast("driverid", "text"), 
            Value(")")
        ])
    )
    q.filter("driverid" => 1)
    df = q |> DataFrame
    
    @test df[1, :full_info] == "Lewis Hamilton (1)"
end

# ─────────────────────────────────────────────────────────────────────────────
# Text alias filtered by a number: the race id as a text code (#851)
# `Concat` is text on both engines. A number compared with it binds as text ("7"); SQLite used to
# bind it native, and `('' || 7) = 7` is false there — no affinity on either side — so the filter
# returned no rows where PostgreSQL returned the race. Both spellings go through the alias path.
# ─────────────────────────────────────────────────────────────────────────────
@testset "A number filter on a text alias matches on both engines (#851)" begin
    for pred in ("race_code" => 7, Q("race_code" => 7))
        q = M.Race.objects
        q.values("raceid", "name", "race_code" => Concat(["raceid", Value("")]))
        q.filter(pred)
        df = q |> DataFrame
        # Exactly the 2009 Turkish Grand Prix — raceid 7 — on both engines.
        @test nrow(df) == 1
        @test df[1, :raceid] == 7
        @test df[1, :race_code] == "7"
    end
end

@testset "Extraction & ToChar" begin
    # Logic: Test explicit Extract and ToChar functions.
    # Why: Provides more control over date/time formatting than standard modifiers.
    q = M.Driver.objects
    q.values(
        "extracted_year"  => Extract("dob", "YEAR"),
        "formatted_date" => ToChar("dob", "DD/MM/YYYY")
    )
    q.filter("driverid" => 1)
    df = q |> DataFrame
    
    @test df[1, :extracted_year] == 1985
    @test df[1, :formatted_date] == "07/01/1985"
end

@testset "Advanced Nesting & Combined Functions" begin
    # Logic: Test nesting multiple functions (e.g., Lower(Trim(...))).
    # Why: Ensures the QueryBuilder can recursively process function objects.
    q = M.Driver.objects
    q.values(
        "driverid",
        "nested_val" => Lower(Trim(Upper(Value("  Lewis  ")))),
        "math_nest"  => Round(Sqrt(Abs(Value(-16.0))), 0)
    )
    q.filter("driverid" => 1)
    df = q |> DataFrame
    
    @test df[1, :nested_val] == "lewis"
    @test df[1, :math_nest] == 4.0
end

@testset "Special Date Functions (Quarter/Quadrimester)" begin
    # Logic: Test the period transforms in both of their shapes.
    # Why: #579 split one name into two meanings. `@quarter` / `@quadrimester` extract the period
    # NUMBER (1-4, 1-3) through a single per-engine dialect function; `@yyyy_q` / `@yyyy_quad`
    # carry the year-qualified label, which is the complex Case/When/Concat expansion both names
    # used to render. Both shapes are pinned here because the split is exactly the kind of change a
    # projection-only test cannot see — the old label form rendered fine and could never be
    # filtered on.
    q = M.Driver.objects
    q.values(
        "driverid",
        "q_num"     => "dob__@quarter",
        "quad_num"  => "dob__@quadrimester",
        "q_label"   => "dob__@yyyy_q",
        "quad_label"=> "dob__@yyyy_quad"
    )
    q.filter("surname" => "Hamilton")
    df = q |> DataFrame

    # Hamilton born 1985-01-07 -> quarter 1, quadrimester 1.
    @test df[1, :q_num] == 1
    @test df[1, :quad_num] == 1
    @test df[1, :q_label] == "1985-Q1"
    @test df[1, :quad_label] == "1985-Q1" # `@yyyy_quad` also uses -Q; the labels are ambiguous alone

    # A driver born in April separates the two, which the January case cannot: month 4 is quarter 2
    # but quadrimester 1. Without a row like this the two transforms are indistinguishable and a
    # renderer that answered `@quadrimester` for both would pass.
    q2 = M.Driver.objects
    q2.values("driverid", "q_num" => "dob__@quarter", "quad_num" => "dob__@quadrimester",
              "q_label" => "dob__@yyyy_q", "quad_label" => "dob__@yyyy_quad")
    q2.filter("dob__@month" => 4)
    df2 = q2 |> DataFrame
    @test nrow(df2) > 0
    @test all(df2.q_num .== 2)
    @test all(df2.quad_num .== 1)
    @test all(endswith.(df2.q_label, "-Q2"))
    @test all(endswith.(df2.quad_label, "-Q1"))

    # #579: the documented filter spelling. It rendered valid SQL, bound the parameter, and
    # returned NOTHING — the label expression could never equal an integer. Asserted against an
    # independently computed count so "it returns rows now" cannot pass with the wrong rows.
    q3 = M.Driver.objects
    q3.filter("dob__@quarter" => 1)
    q3.values("driverid")
    n_filtered = nrow(q3 |> DataFrame)
    all_dob = (M.Driver.objects.values("dob") |> DataFrame).dob
    n_expected = count(x -> !ismissing(x) && Dates.month(Dates.Date(string(x)[1:10])) <= 3, all_dob)
    @test n_filtered == n_expected
    @test n_filtered > 0

    # …and a value no quarter can express is refused rather than matching nothing. The REFUSAL is
    # what #579 asserts here and it is unchanged; only the type moved. #576 converted
    # `format_quarter_sql`'s `InvalidValueError` to `FilterError` on a read; #971 moved it back, so a
    # refused value raises `InvalidValueError` on a filter as on a write, located on the transform.
    @test_throws PormG.InvalidValueError M.Driver.objects.filter("dob__@quarter" => 7).values("driverid").list()
    @test_throws PormG.InvalidValueError M.Driver.objects.filter("dob__@quarter" => "abc").values("driverid").list()

    # #586: the label as a FILTER key. The predicate path rendered the label's CONCAT/CASE
    # expansion twice and kept both sets of parameters, so this statement bound nineteen values for
    # ten placeholders and the driver refused it on both engines. Asserted against an independently
    # computed set — the drivers born in Q1 of Hamilton's year — so it cannot pass with wrong rows.
    q6 = M.Driver.objects
    q6.values("driverid", "surname")
    q6.filter("dob__@yyyy_q" => "1985-Q1")
    df6 = q6 |> DataFrame
    expected_q1_1985 = sort([r.driverid for r in eachrow(M.Driver.objects.values("driverid", "dob") |> DataFrame)
                             if !ismissing(r.dob) && (d = Dates.Date(string(r.dob)[1:10]); Dates.year(d) == 1985 && Dates.month(d) <= 3)])
    @test sort(df6.driverid) == expected_q1_1985
    @test "Hamilton" in df6.surname

    q7 = M.Driver.objects
    q7.values("driverid")
    q7.filter("dob__@yyyy_quad" => "1985-Q1")
    df7 = q7 |> DataFrame
    expected_quad1_1985 = sort([r.driverid for r in eachrow(M.Driver.objects.values("driverid", "dob") |> DataFrame)
                                if !ismissing(r.dob) && (d = Dates.Date(string(r.dob)[1:10]); Dates.year(d) == 1985 && Dates.month(d) <= 4)])
    @test sort(df7.driverid) == expected_quad1_1985
    @test length(expected_quad1_1985) >= length(expected_q1_1985)

    # …and membership over two labels is the union of the two quarters.
    q8 = M.Driver.objects
    q8.values("driverid")
    q8.filter("dob__@yyyy_q__@in" => ["1985-Q1", "1985-Q2"])
    df8 = q8 |> DataFrame
    expected_h1_1985 = sort([r.driverid for r in eachrow(M.Driver.objects.values("driverid", "dob") |> DataFrame)
                             if !ismissing(r.dob) && (d = Dates.Date(string(r.dob)[1:10]); Dates.year(d) == 1985 && Dates.month(d) <= 6)])
    @test sort(df8.driverid) == expected_h1_1985

    # #587: ORDER BY on the label with a WHERE value present. The label binds nine operands, and
    # before #587 SQLite filed them in a bucket that flattened BEFORE the WHERE value while the
    # ORDER BY text printed after it — the predicate compared against the label's separator, the
    # label received the predicate's value, and the statement returned the wrong rows (usually
    # none) with no error. Asserted against the unordered query's row set, so "it returns rows
    # now" cannot pass with the wrong ones, and against the label order of the rows it returns.
    q4 = M.Driver.objects
    q4.values("driverid", "q_label" => "dob__@yyyy_q")
    q4.filter("dob__@month" => 4)
    q4.order_by("dob__@yyyy_q")          # projected under ANOTHER name: not an alias hit
    q5 = M.Driver.objects
    q5.values("driverid", "dob")
    q5.filter("dob__@month" => 4)
    q5.order_by("-dob__@yyyy_q")
    df4 = q4 |> DataFrame
    @test nrow(df4) == nrow(df2)
    @test sort(df4.driverid) == sort(df2.driverid)
    @test issorted(df4.q_label)
    @test all(endswith.(df4.q_label, "-Q2"))

    # The unprojected spelling, descending, with the WHERE value bound through a joined path — a
    # second value the misbind would have displaced. A backend with no `NULLS FIRST`/`NULLS LAST`
    # refuses it, since placing the expression's NULLs would bind its values twice (#1271); the
    # projected name its message gives orders the same rows there.
    if !requires(:nulls_order)
      err = try q5 |> DataFrame; nothing catch e; e end
      @test err isa PormG.BackendCapabilityError && occursin("NULLS FIRST", err.msg)
      q5 = M.Driver.objects
      q5.values("driverid", "dob", "q" => "dob__@yyyy_q")
      q5.filter("dob__@month" => 4)
      q5.order_by("-q")
    end
    df5 = q5 |> DataFrame
    @test sort(df5.driverid) == sort(df2.driverid)
    years5 = [Dates.year(Dates.Date(string(x)[1:10])) for x in df5.dob]
    @test issorted(years5; rev = true)
end

@testset "Date Functions & Modifiers" begin
    # Logic: Test date extraction features (Year, Month, Day) using "__@modifier" syntax.
    # Expected SQL: SELECT EXTRACT(YEAR FROM "dob") FROM "drivers" ...
    # Why: Native lookup-style syntax for date parts is a core PormG feature.
    
    # Test values extraction
    q = M.Driver.objects
    q.values(
        "driverid",
        "forename",
        "birth_year"  => "dob__@year",
        "birth_month" => "dob__@month",
        "birth_day"   => "dob__@day"
    )
    q.filter("surname" => "Hamilton")
    df = q |> DataFrame
    
    @test df[1, :birth_year] == 1985
    @test df[1, :birth_month] == 1
    @test df[1, :birth_day] == 7

    # Test complex date modifiers (the year-qualified quarter LABEL, which is the Case/When/Concat
    # expansion — `@quarter` itself is the plain period number since #579).
    q_complex = M.Driver.objects.values("driverid", "q" => "dob__@yyyy_q")
    q_complex.filter("surname" => "Hamilton")
    df_complex = q_complex |> DataFrame
    @test df_complex[1, :q] == "1985-Q1"

    # Test filter modifiers
    q2 = M.Driver.objects.filter("dob__@year" => 1985, "dob__@month" => 1)
    df2 = q2 |> DataFrame
    @test any(x -> x.surname == "Hamilton", eachrow(df2))
end

@testset "Null Checks (ISNULL)" begin
    # Logic: Test the @isnull operator for both TRUE and FALSE.
    # Why: Essential for finding records with missing or present data.
    
    # Check for non-null (nationality should not be null for most drivers)
    count_not_null = M.Driver.objects.filter("nationality__@isnull" => false).count()
    @test count_not_null > 800
    
    # Check for null (some drivers might not have a 'code' in the dataset)
    count_null = M.Driver.objects.filter("code__@isnull" => true).count()
    @test count_null >= 0 # Just verify it doesn't crash
end

@testset "Complex reporting scenarios" begin
    # Cleanup and setup
    # M.Result is the central table linking Drivers, Constructors and Races
    
    @testset "Case/When with nested F arithmetic and Q objects" begin
        # Scenario: Find results where the race happened more than 30 days after driver's DOB
        # but less than 200000 days (arbitrary example for testing arithmetic)
        
        # Note: In F1 dataset, races and drivers have a big gap, so 30 days is always true.
        # We just want to check if the SQL generates correctly and executes.
        
        # `"raceid__year"`, the race's year through the ForeignKey — not `"raceid__@year"`, the
        # `@year` transform applied to the integer key column. The transform spelling used to be
        # rendered as this very column by accident: its memo key (`raceid__year`) collided with the
        # projection below, and the filter path reused the projection's rendered text. #586 stopped
        # a filter reusing a memoized expression that binds or transforms, so the transform now
        # renders what it says — `EXTRACT(YEAR FROM "raceid")`, which PostgreSQL rejects on an
        # integer and SQLite evaluates to NULL, silently matching nothing.
        query = M.Result.objects.filter("raceid__year" => 2024,
           Q(
               F("raceid__date") > F("driverid__dob") + 30,
               F("raceid__date") <= F("driverid__dob") + 10957 # Using large number to match some data
            )
        );
        
        query.values(
            "raceid__year",
            "driverid__surname",
            "driverid__dob",
            "is_within_range" => Sum(
                Case(
                    When(
                        Q(
                            F("raceid__date") > F("driverid__dob") + 30,
                            F("raceid__date") <= F("driverid__dob") + 10957
                        ),
                        then=1
                    ),
                    default=0
                )
            )
        );
        
        query.order_by("-raceid__year", "driverid__surname");
        query.limit(10);
        
        # # Test generation
        # sql = query |> show_query
        # @test contains(sql, "CASE")
        # @test contains(sql, ">")
        # @test contains(sql, "<=")
        # @test contains(sql, "interval") # Our F logic uses interval for date arithmetic
        
        # Test execution
        # query |> show_query  # For debugging
        df = query |> DataFrame
        @test size(df, 1) == 10
        @test "is_within_range" in names(df)
        alonso_data = df[df.driverid__surname .== "Alonso", :]
        @test isempty(alonso_data) # More then 30 years old, should not match
        albon_data = df[df.driverid__surname .== "Albon", :]
        @test !isempty(albon_data) # More then 30 years old, should not match
        @test albon_data.is_within_range[1] == 24
    end

    @testset "Qor with __isnull and explicit values in When" begin
        # Scenario: Count results where status is either null or 1
        query = M.Result.objects
        query.values(
            "raceid__year",
            "statusid",
            "special_count" => Sum(
                Case(
                    When(
                        Qor(
                            "statusid" => 2,
                            "statusid" => 1
                        ),
                        then=1
                    ),
                    default=0
                )
            )
        )
        query.order_by("-raceid__year", "statusid")
        query.limit(5)
        
        df = query |> DataFrame
        @test size(df, 1) == 5
        @test "special_count" in names(df)
        @test df[1, :special_count] == 287
        @test df[2, :special_count] == 2
        @test df[3, :special_count] == 0
        

    end

    @testset "When with __@in operator" begin
        # Scenario: Filter by a list of IDs inside a Case/When
        lucky_positions = [1, 2, 3]
        query = M.Result.objects
        query.values(
            "driverid__surname",
            "podiums" => Sum(
                Case(
                    When("positionorder__@in" => lucky_positions, then=1),
                    default=0
                )
            )
        )
        query.order_by("-podiums")
        query.limit(5)

        insp = query |> inspect_query
        @info insp[:sql_text]
        
        df = query |> DataFrame
        @test size(df, 1) == 5
        @test "podiums" in names(df)
        @test df[1, :podiums] == 202
        @test df[1, :driverid__surname] == "Hamilton"
    end

    @testset "When with simple Pair (non-Q syntax)" begin
        # Scenario: Use When with a direct Pair instead of wrapping in Q()
        # Expected SQL: ... WHEN "driverid" = 1 THEN 1 ELSE 0 END ...
        # Why: Verify that single conditions work without Q wrapper
        query = M.Result.objects
        query.values(
            "driverid",
            "is_hamilton" => Sum(
                Case(
                    When("driverid" => 1, then=1),
                    default=0
                )
            )
        )
        query.order_by("driverid")
        query.limit(5)
        
        df = query |> DataFrame
        @test size(df, 1) > 0
        @test "is_hamilton" in names(df)
        # Hamilton (driverid=1) should have is_hamilton > 0
        @test df[1, :is_hamilton] == 356
    end

    @testset "When with operator modifier syntax" begin
        # Scenario: Use When with operator modifiers (__@gt, __@lte, etc.)
        # Expected SQL: ... WHEN "points" > 10 THEN 1 ELSE 0 END ...
        # Why: Verify that string-based operator syntax works in When conditions
        query = M.Result.objects
        query.values(
            "driverid__surname",
            "high_points_count" => Sum(
                Case(
                    When("points__@gt" => 10, then=1),
                    default=0
                )
            )
        )
        query.order_by("-high_points_count")
        query.limit(5)
        
        df = query |> DataFrame
        @test size(df, 1) > 0
        @test "high_points_count" in names(df)
        @test df[1, :high_points_count] > 0
    end

    @testset "When with date modifiers in filter" begin
        # Scenario: Use date extraction modifiers (__@year, __@month) in When conditions
        # Expected SQL: ... WHEN EXTRACT(YEAR FROM "date") = 2024 THEN 1 ELSE 0 END ...
        # Why: Verify that date functions work inside When
        query = M.Result.objects
        query.values(
            "raceid__year",
            "races_2024" => Sum(
                Case(
                    When("raceid__date__@year" => 2024, then=1),
                    default=0
                )
            )
        )
        query.order_by("-races_2024")
        query.limit(3)
        
        df = query |> DataFrame
        @test size(df, 1) > 0
        @test "races_2024" in names(df)
        @test df[1, :races_2024] > 0
    end

    @testset "Nested Case inside Case" begin
        # Scenario: Complex conditional logic with nested Case statements for numeric results
        # Expected SQL: CASE WHEN ... THEN ... ELSE CASE WHEN ... THEN ... END END
        # Why: Verify that Case functions can be nested for hierarchical logic
        query = M.Result.objects
        query.values(
            "driverid__surname",
            "complex_points" => Sum(
                Case(
                    [
                        When("points__@gt" => 15, then=3),
                        When("points__@gt" => 10, then=2),
                        When("points__@gt" => 0, then=1)
                    ],
                    default=0
                )
            )
        )
        query.order_by("driverid__surname")
        query.limit(3)
        
        df = query |> DataFrame
        @test size(df, 1) == 3
        @test "complex_points" in names(df)
    end

    @testset "Complex Qor with combined Q logic" begin
        # Scenario: Combine multiple Q objects inside Qor for sophisticated filtering
        # Expected SQL: ... OR (cond1 AND cond2) OR (cond3 AND cond4) ...
        # Why: Verify that Qor can handle combined AND conditions
        query = M.Result.objects
        query.values(
            "driverid__surname",
            "raceid__year",
            "special_results" => Sum(
                Case(
                    When(
                        Qor(
                            Q("points__@gt" => 15, "positionorder__@lte" => 3),  # High points AND podium
                            Q("points" => 0, "statusid" => 3)  # Zero points or specific status
                        ),
                        then=1
                    ),
                    default=0
                )
            )
        )
        query.order_by("-special_results")
        query.limit(5)
        
        df = query |> DataFrame
        @test size(df, 1) > 0
        @test "special_results" in names(df)
    end

    @testset "When with chained join in filter" begin
        # Scenario: Use deep join path (__model__field) inside When condition
        # Expected SQL: ... WHEN "circuit"."country" = 'Monaco' THEN 1 ELSE 0 END ...
        # Why: Verify that multi-level joins work in When conditions
        query = M.Result.objects
        query.values(
            "raceid__circuitid__name",
            "raceid__circuitid__country",
            "monaco_races" => Sum(
                Case(
                    When("raceid__circuitid__country" => "Monaco", then=1),
                    default=0
                )
            )
        )
        query.order_by("-monaco_races", "raceid__circuitid__name")
        query.limit(5)
        
        df = query |> DataFrame
        @test size(df, 1) > 0
        @test "monaco_races" in names(df)
        # Check if Monaco appears in results
        @test any(df.raceid__circuitid__country .== "Monaco")
        @test df[df.raceid__circuitid__country .== "Monaco", :monaco_races][1] > 0
    end

    @testset "Multiple When clauses with different operator types" begin
        # Scenario: Use various operators (@lte, @range, @isnull, __in) in different When clauses
        # Expected SQL: Multiple WHEN clauses with different operator styles - must return numeric type
        # Why: Verify that all operator types work interchangeably in When
        query = M.Result.objects
        query.values(
            "driverid__surname",
            "result_classification" => Sum(
                Case(
                    [
                        When("positionorder__@lte" => 3, then=3),  # Podium
                        When("positionorder__@range" => [4, 10], then=2),  # Points
                        When("statusid__@isnull" => false, then=1)  # Classified
                    ],
                    default=0
                )
            )
        )
        query.order_by("driverid__surname")
        query.limit(5)
        
        df = query |> DataFrame
        @test size(df, 1) == 5
        @test "result_classification" in names(df)
    end

    # @testset "Case with only default (no When clauses)" begin
    #     # Scenario: Use Case with just a default value (edge case)
    #     # Expected SQL: This should still generate valid SQL, even without WHEN
    #     # Why: Verify edge case handling and robustness
    #     query = M.Driver.objects
    #     query.values(
    #         "driverid",
    #         "forename",
    #         "constant_value" => Case([], default=Value("No Condition"))
    #     )
    #     query.filter("driverid__@lte" => 5)
        
    #     df = query |> DataFrame
    #     @test size(df, 1) == 5
    #     @test "constant_value" in names(df)
    #     @test all(df.constant_value .== "No Condition")
    # end

    @testset "When with F expression using comparison operators" begin
        # Scenario: Test F expressions with comparison operators in filter() context
        # Expected SQL: ... WHEN (F logic) THEN ... - demonstrating that F works inside filter
        # Why: Verify that F expressions are used for field-to-field comparisons, while string operators (__@) are for field-to-value
        query = M.Result.objects
        query.filter(
            Q(
                F("raceid__date") > F("driverid__dob") + 10950,  # Field-to-field comparison (F is here)
                "points__@gte" => 15  # Field-to-value uses string operators
            )
        )
        query.values(
            "driverid__surname",
            "raceid__year",
            "points",
            "points_gte_15" => Sum(
                Case(
                    When("points__@gte" => 15, then=1),  # String operator in When
                    default=0
                )
            )
        )
        query.order_by("driverid__surname")
        query.limit(5)
        
        df = query |> DataFrame
        @test size(df, 1) <= 5
        @test "points_gte_15" in names(df)
        @test all(df.points_gte_15 .>= 0)
    end

    @testset "Distinct Aggregates" begin
        # Logic: Test the 'distinct' parameter in aggregate functions.
        # Why: Ensures we can count unique values (e.g., how many unique constructors won).
        q = M.Result.objects
        q.values(
            "total_wins" => Count("resultid"),
            "unique_constructors" => Count("constructorid", distinct=true)
        )
        q.filter("positionorder" => 1) # Only winners
        df = q |> DataFrame
        
        # In history, multiple winners exist, but fewer constructors than total races won
        @test df[1, :total_wins] > df[1, :unique_constructors]
        @test df[1, :unique_constructors] > 10 # More than 10 brands won in F1 history
    end

    @testset "Having Clause (Aggregate Filtering)" begin
        # Logic: Test filtering results based on aggregated values.
        # Why: Essential for queries like "Teams with more than 100 wins".
        q = M.Result.objects
        q.values(
            "constructorid__name",
            "win_count" => Count("resultid")
        )
        q.filter("positionorder" => 1)
        # The filter on "win_count" should be automatically moved to HAVING because "win_count" 
        # is an alias for an aggregate in the SELECT clause.
        q.filter("win_count__@gt" => 100) 
        
        df = q |> DataFrame
        
        # Giants like Ferrari, McLaren, Williams, Mercedes, Red Bull should be here
        @test size(df, 1) >= 5 
        @test all(df.win_count .> 100)
        @test "Ferrari" in df.constructorid__name
    end

    @testset "Advanced F-Expression Math" begin
        # Logic: Test subtraction, multiplication, and division in F expressions.
        # Why: These common arithmetic operations must be correctly translated to SQL.
        q = M.Result.objects.values(
            "resultid",
            "points",
            "grid",
            "p_minus_one" => F("points") - 1,
            "p_times_two" => F("points") * 2,
            "p_div_two"   => F("points") / 2.0,
            "composite"   => (F("points") + F("grid")) / 2
        );
        q.filter("points__@gt" => 20);
        q.limit(5);
        df = q |> DataFrame
        
        @test size(df, 1) == 5
        @test df[1, :p_minus_one] == df[1, :points] - 1
        @test df[1, :p_times_two] == df[1, :points] * 2
        @test df[1, :p_div_two]   == df[1, :points] / 2.0
        @test df[1, :composite]   == (df[1, :points] + df[1, :grid]) / 2
    end

    @testset "Variadic Greatest/Least" begin
        # Logic: Test that Greatest/Least can handle more than 2-3 arguments.
        # Why: Verified variadic support in the type system.
        q = M.Driver.objects
        q.values(
            "max_of_many" => Greatest(Value(1), Value(5), Value(10), Value(2), Value(8)),
            "min_of_many" => Least(Value(100), Value(50), Value(25), Value(75), Value(10))
        )
        q.filter("driverid" => 1)
        df = q |> DataFrame
        
        @test df[1, :max_of_many] == 10
        @test df[1, :min_of_many] == 10
    end
end

@testset "PormGsuffix Operator Integration Tests" begin
    # Logic: Iterate through all operators defined in PormGsuffix and execute them against the database.
    # Why: End-to-end validation that each operator generates correct SQL and returns expected results.
    # Disclaimer: These are integration tests using the F1 dataset; results depend on the data.

    @testset "Comparison Operators (gt, gte, lt, lte, ne)" begin
        # Test: driverid > 100 (gt)
        q_gt = M.Driver.objects.filter("driverid__@gt" => 100).values("driverid").distinct().order_by("driverid")
        df_gt = q_gt |> DataFrame
        @test all(df_gt.driverid .> 100)
        @test size(df_gt, 1) == 761

        # Test: driverid >= 100 (gte)
        q_gte = M.Driver.objects.filter("driverid__@gte" => 100).values("driverid").distinct().order_by("driverid")
        df_gte = q_gte |> DataFrame
        @test all(df_gte.driverid .>= 100)
        @test size(df_gte, 1) == 762

        # Test: driverid < 50 (lt)
        q_lt = M.Driver.objects.filter("driverid__@lt" => 50).values("driverid").distinct().order_by("driverid")
        df_lt = q_lt |> DataFrame
        @test all(df_lt.driverid .< 50)

        # Test: driverid <= 50 (lte)
        q_lte = M.Driver.objects.filter("driverid__@lte" => 50).values("driverid").distinct().order_by("driverid")
        df_lte = q_lte |> DataFrame
        @test all(df_lte.driverid .<= 50)
        @test size(df_lte, 1) == 50

        # Test: driverid != 1 (ne)
        q_ne = M.Driver.objects.filter("driverid__@ne" => 1).values("driverid").distinct().order_by("driverid")
        df_ne = q_ne |> DataFrame
        @test all(df_ne.driverid .!= 1)
    end

    @testset "DISTINCT + ORDER BY must project the sort key (#76)" begin
        # A DISTINCT query that orders by a column outside its projection is rejected by PostgreSQL
        # (and the SQL standard) but runs with a nondeterministic DISTINCT/order interaction on
        # SQLite. PormG raises on both backends so the behavior is identical whichever backend this
        # suite runs against. See issue #76.

        # Misaligned: distinct driverids ordered by surname (not projected) -> raises everywhere.
        @test_throws PormGError begin
            M.Driver.objects.values("driverid").distinct().order_by("surname") |> DataFrame
        end

        # The error is actionable and discriminating (names the column + the DISTINCT context) —
        # not a bare @test_throws that any ArgumentError would satisfy.
        err = try
            M.Driver.objects.values("driverid").distinct().order_by("surname") |> DataFrame
            nothing
        catch e
            e
        end
        @test err isa PormGError
        msg = sprint(showerror, err)
        @test occursin("surname", msg)
        @test occursin("DISTINCT", msg)

        # The guard does not over-fire: aligned forms still execute end to end.
        #   - the order key IS the projected column
        df_aligned = M.Driver.objects.values("driverid").distinct().order_by("driverid") |> DataFrame
        @test issorted(df_aligned.driverid)
        #   - the sort key is included in a multi-column projection. driverid is the PK, so distinct
        #     (driverid, surname) is exactly one row per driver — the same 861 the fixture seeds.
        #     (Row *order* is left to the backend collation — asserting it here with Julia's codepoint
        #     `issorted` would spuriously fail on accented/mixed-case surnames; NULL/collation ordering
        #     is covered by the #75 tests. What matters for #76 is that the guard did not over-fire.)
        df_both = M.Driver.objects.values("driverid", "surname").distinct().order_by("surname") |> DataFrame
        @test nrow(df_both) == 861
        @test Set(names(df_both)) == Set(["driverid", "surname"])
    end

    @testset "Range Operator (range / BETWEEN)" begin
        # Test: driverid BETWEEN 50 AND 100
        q_range = M.Driver.objects.filter("driverid__@range" => [50, 100]).order_by("driverid").values("driverid")
        df_range = q_range |> DataFrame
        @test all(df_range.driverid .>= 50 .&& df_range.driverid .<= 100)
        @test size(df_range, 1) == 51
    end

    @testset "IN and NOT IN Operators (in, nin)" begin
        # Test: driverid IN (1, 2, 3)  (in)
        lucky_ids = [1, 2, 3]
        q_in = M.Driver.objects.filter("driverid__@in" => lucky_ids).order_by("driverid").values("driverid")
        df_in = q_in |> DataFrame
        @test size(df_in, 1) == 3
        @test df_in[1, :driverid] == 1
        @test df_in[2, :driverid] == 2
        @test df_in[3, :driverid] == 3

        # Test: driverid NOT IN (1, 2, 3)  (nin)
        q_nin = M.Driver.objects.filter("driverid__@nin" => lucky_ids).order_by("driverid").values("driverid")
        df_nin = q_nin |> DataFrame
        @test all(df_nin.driverid .∉ Ref(lucky_ids))
        @test size(df_nin, 1) > 0
    end

    @testset "String Match Operators (contains, icontains, startswith, endswith)" begin
        # Test: surname LIKE '%ilton%' (contains)
        q_contains = M.Driver.objects.filter("surname__@contains" => "ilton").values("surname")
        df_contains = q_contains |> DataFrame
        @test all(occursin.("ilton", df_contains.surname))

        # Test: surname ILIKE '%HAM%' (case-insensitive contains)
        q_icontains = M.Driver.objects.filter("surname__@icontains" => "HAM").values("surname")
        df_icontains = q_icontains |> DataFrame
        @test all(occursin.("HAM", uppercase.(df_icontains.surname)))

        # Test: nationality LIKE 'British%' (startswith)
        q_startswith = M.Driver.objects.filter("nationality__@startswith" => "British").values("nationality")
        df_startswith = q_startswith |> DataFrame
        if size(df_startswith, 1) > 0
            @test all(startswith.(df_startswith.nationality, "British"))
        end

        # Test: code LIKE '%AM' (endswith)
        q_endswith = M.Driver.objects.filter("code__@endswith" => "AM").values("code")
        df_endswith = q_endswith |> DataFrame
        @test all(endswith.(df_endswith.code, "AM"))
    end

    @testset "NULL Check Operator (isnull)" begin
        # Test: code IS NOT NULL  (isnull => false)
        q_not_null = M.Driver.objects.filter("code__@isnull" => false).values("code")
        df_not_null = q_not_null |> DataFrame
        @test all(.!(ismissing.(df_not_null.code)) .& (df_not_null.code .!= ""))

        # Test: code IS NULL  (isnull => true)
        q_null = M.Driver.objects.filter("code__@isnull" => true)
        df_null = q_null |> DataFrame
        # Some drivers may not have a code; if the query returns results, verify they're null
        if size(df_null, 1) > 0
            # At least some should be missing or empty
            @test any(ismissing.(df_null.code))
        end
    end

    @testset "Exact Equality (default operator without suffix)" begin
        # Test: driverid = 1  (implicit = operator)
        q_exact = M.Driver.objects.filter("driverid" => 1).values("driverid", "forename")
        df_exact = q_exact |> DataFrame
        @test size(df_exact, 1) == 1
        @test df_exact[1, :driverid] == 1
        @test df_exact[1, :forename] == "Lewis"
    end

    @testset "Combined operator filtering (multiple filters)" begin
        # Test: Multiple operators in a single query
        q_multi = M.Driver.objects.filter(
            "driverid__@gt" => 10,
            "driverid__@lte" => 50,
            "nationality__@icontains" => "British"
        ).values("driverid", "nationality").order_by("driverid")
        df_multi = q_multi |> DataFrame
        @test all(df_multi.driverid .> 10 .&& df_multi.driverid .<= 50)
        if size(df_multi, 1) > 0
            @test all(contains.(uppercase.(df_multi.nationality), "BRITISH"))
        end
    end
end

@testset "SQL Functions wrapping F() arithmetic expressions" begin
    # This test set covers the feature gap where FExpression (SQLTypeF) could not be
    # used as the column argument of SQL functions like Round, Abs, Floor, Ceil, etc.
    #
    # Root cause fixed: FObject.column union type now includes SQLTypeF so any arithmetic
    # expression produced by F() operators is accepted as a function argument.
    #
    # Pattern being tested: Round(F("field") * scalar, precision)
    #                        Abs(F("field") - scalar)
    #                        Floor / Ceil wrapping F arithmetic
    #                        Aggregate function wrapping FExpression (e.g. Round(Sum("x") / Count("y"), n))
    #                        Nesting: Round(Abs(F("field") - scalar), precision)

    @testset "Round wrapping F arithmetic" begin
        # Scenario: Project a rounded 10% bonus on race points.
        # Expected SQL shape: ROUND((T."points" * ?), ?)
        # The raw arithmetic value F("points") * 1.1 and its rounded counterpart are
        # both projected so we can verify the relationship in Julia.
        q = M.Result.objects
        q.values(
            "resultid",
            "points",
            "raw_bonus"    => F("points") * 1.1,
            "round_bonus0" => Round(F("points") * 1.1)
        )
        q.filter("points__@gt" => 0.0)
        q.order_by("resultid")
        q.limit(10)

        insp = q |> inspect_query
        # @info insp[:sql_text]

        df = q |> DataFrame
        @test size(df, 1) == 10
        @test "round_bonus0" in names(df)

        # To a whole number, half away from zero as both engines' `round` is.
        @test all(eachrow(df)) do row
            isapprox(Float64(row.round_bonus0), round(row.raw_bonus, RoundNearestTiesAway); atol=1e-6)
        end
        # To two places each engine rounds with its own ROUND (#1061): PostgreSQL the decimal form,
        # SQLite the double, so a decimal tie can differ in its last digit and by no more.
        q2 = M.Result.objects
        q2.values("raw" => F("points") * 1.1, "x" => Round(F("points") * 1.1, 2))
        q2.filter("points__@gt" => 0.0)
        df2 = q2 |> DataFrame
        @test nrow(df2) > 0
        @test all(eachrow(df2)) do row
            abs(Float64(row.x) - round(Float64(row.raw), RoundNearestTiesAway; digits = 2)) <= 0.01 + 1e-9
        end
    end

    @testset "Abs wrapping F arithmetic" begin
        # Scenario: Compute absolute deviation from 10 points for every scored result.
        # Expected SQL shape: ABS((T."points" - ?))
        q = M.Result.objects
        q.values(
            "resultid",
            "points",
            "deviation" => Abs(F("points") - 10.0)
        )
        q.filter("points__@gt" => 0.0)
        q.order_by("resultid")
        q.limit(10)

        df = q |> DataFrame
        @test size(df, 1) == 10
        @test "deviation" in names(df)

        @test all(eachrow(df)) do row
            isapprox(Float64(row.deviation), abs(row.points - 10.0); atol=1e-6)
        end
    end

    @testset "Floor and Ceil wrapping F arithmetic" begin
        # Scenario: Floor / Ceil the halved grid position so we can bucket drivers per lap.
        # Expected SQL shape: FLOOR((T."grid" / ?))  and  CEIL((T."grid" / ?))
        q = M.Result.objects
        q.values(
            "resultid",
            "grid",
            "floor_half" => Floor(F("grid") / 2.0),
            "ceil_half"  => Ceil(F("grid") / 2.0)
        )
        q.filter("grid__@gt" => 0)
        q.order_by("resultid")
        q.limit(10)

        df = q |> DataFrame
        @test size(df, 1) == 10
        @test "floor_half" in names(df)
        @test "ceil_half"  in names(df)

        @test all(eachrow(df)) do row
            Float64(row.floor_half) == floor(row.grid / 2.0) &&
            Float64(row.ceil_half)  == ceil(row.grid / 2.0)
        end
    end

    @testset "Aggregate expression wrapped in Round" begin
        # Scenario: Average points per result, rounded to a whole number.
        # Sum("points") / Count("resultid") produces an FExpression (field_name=FObject, ...),
        # and Round(that_expression) must accept it via the fixed FObject.column type.
        #
        # Expected SQL shape: ROUND((SUM(T."points") / COUNT(T."resultid")), ?)
        q = M.Driver_standings.objects
        q.values(
            "driverid",
            "total_points"  => Sum("points"),
            "total_entries" => Count("driverstandingsid"),
            "avg_pts_round" => Round(Sum("points") / Count("driverstandingsid"))
        )
        q.filter("raceid__year" => 2021)
        q.order_by("-total_points")
        q.limit(5)

        df = q |> DataFrame
        @test size(df, 1) == 5
        @test "avg_pts_round" in names(df)

        @test all(eachrow(df)) do row
            expected = round(Float64(row.total_points) / row.total_entries, RoundNearestTiesAway)
            isapprox(Float64(row.avg_pts_round), expected; atol=1e-6)
        end
    end

    @testset "Nested: Round wrapping Abs wrapping F arithmetic" begin
        # Scenario: Compound nesting — first take the absolute deviation from 12.5, then round it.
        # This validates that FExpression flows through multiple layers of FObject.column.
        # Expected SQL shape: ROUND(ABS((T."points" - ?)), ?)
        q = M.Result.objects
        q.values(
            "resultid",
            "points",
            "rounded_dev" => Round(Abs(F("points") - 12.5))
        )
        q.filter("points__@gt" => 0.0)
        q.order_by("resultid")
        q.limit(10)

        df = q |> DataFrame
        @test size(df, 1) == 10
        @test "rounded_dev" in names(df)

        @test all(eachrow(df)) do row
            expected = round(abs(row.points - 12.5), RoundNearestTiesAway)
            isapprox(Float64(row.rounded_dev), expected; atol=1e-6)
        end
    end

    @testset "F expression as column of Lower / Upper (string coercion path)" begin
        # Scenario: Lower / Upper must also accept FExpression for completeness, even though
        # calling string functions on numeric fields is not typical usage. We verify the
        # type acceptance by wrapping a Cast-produced expression.
        # Expected SQL shape: LOWER(CAST((T."driverid")::text AS text))  (PostgreSQL)
        #                      LOWER(CAST(T."driverid" AS text))          (SQLite)
        q = M.Driver.objects
        q.values(
            "driverid",
            "lower_cast" => Lower(Cast(F("driverid"), "text"))
        )
        q.filter("driverid__@lte" => 3)
        q.order_by("driverid")

        df = q |> DataFrame
        @test size(df, 1) == 3
        @test "lower_cast" in names(df)
        # driverid 1, 2, 3 cast to text and lowercased
        @test df[1, :lower_cast] == "1"
        @test df[2, :lower_cast] == "2"
        @test df[3, :lower_cast] == "3"
    end

    @testset "Joined-path SQLField inputs remain accepted by helpers" begin
        # Scenario: helper constructors should still accept SQLField carrying joined paths,
        # not just direct field names or F expressions. This protects against narrowing the
        # helper signatures beyond what the query builder already knows how to render.
        q = M.Result.objects
        q.values(
            "resultid",
            "surname_raw" => "driverid__surname",
            "code_raw" => "driverid__code",
            "year_raw" => "raceid__year",
            "surname_lower" => Lower(PormG.QueryBuilder.SQLField("driverid__surname")),
            "code_trimmed" => Trim(PormG.QueryBuilder.SQLField("driverid__code")),
            "year_text" => Cast(PormG.QueryBuilder.SQLField("raceid__year"), "text")
        )
        q.filter("driverid__code__@isnull" => false)
        q.order_by("resultid")
        q.limit(10)

        df = q |> DataFrame
        @test size(df, 1) == 10
        @test "surname_lower" in names(df)
        @test "code_trimmed" in names(df)
        @test "year_text" in names(df)

        @test all(eachrow(df)) do row
            row.surname_lower == lowercase(row.surname_raw) &&
            row.code_trimmed == strip(row.code_raw) &&
            row.year_text == string(row.year_raw)
        end
    end

    @testset "Extract and ToChar accept SQLField and F inputs" begin
        # Scenario: Extract/ToChar should be consistent with the other helper constructors
        # and accept both SQLField(joined path) and F(date_field) inputs.
        q = M.Result.objects
        q.values(
            "resultid",
            "race_date_raw" => "raceid__date",
            "race_year_from_field" => Extract(PormG.QueryBuilder.SQLField("raceid__date"), "YEAR"),
            "race_date_fmt_field" => ToChar(PormG.QueryBuilder.SQLField("raceid__date"), "YYYY-MM-DD"),
            "race_year_from_f" => Extract(F("raceid__date"), "YEAR"),
            "race_date_fmt_f" => ToChar(F("raceid__date"), "YYYY-MM-DD")
        )
        q.order_by("resultid")
        q.limit(10)

        df = q |> DataFrame
        @test size(df, 1) == 10

        @test all(eachrow(df)) do row
            date_str = string(row.race_date_raw)[1:10]
            expected_year = parse(Int, date_str[1:4])
            row.race_year_from_field == expected_year &&
            row.race_year_from_f == expected_year &&
            row.race_date_fmt_field == date_str &&
            row.race_date_fmt_f == date_str
        end
    end
end

@testset "#74 Aggregate fan-out guard" begin
    # Logic: COUNT/SUM/AVG over a column a to-many join (reverse FK / M2M) row-multiplies must RAISE the
    #        #74 guard *specifically* (cause-checked, not just any ArgumentError); aggregating the
    #        to-many table's OWN column under a single to-many returns the CORRECT recomputed value;
    #        MAX/MIN and distinct=true are exempt; two to-many joins (n>=2), M2M, and un-attributable
    #        expressions raise; a plain aggregate is correct and unaffected.
    # Why: a base/parent column aggregated under a to-many join returns a confidently-wrong number
    #      (verified 36x inflation on driver_standings). Fail-loud guard for issue #74.

    # Returns the thrown error (or nothing). is_fanout confirms it is the #74 guard, so an unrelated
    # ArgumentError (e.g. a bad field path) cannot masquerade as a passing raise.
    fanout_err(f) = try; f(); nothing; catch e; e; end
    is_fanout(e)  = e isa PormGError && occursin("fan-out", e.msg)

    did = 1  # F1 dataset: driver 1 (Hamilton) has many driver_standings rows.

    # CASE B — base-table pk under a to-many join → inflated → raise (cause-checked).
    qB = M.Driver.objects
    qB.values("nationality", "n" => Count("driverid"))
    qB.filter("driver_standings__position__@gte" => 1)
    @test is_fanout(fanout_err(() -> (qB |> DataFrame)))

    # SUM / AVG over a BASE column under a to-many must also raise — the guard is not COUNT-only.
    qSum = M.Driver.objects
    qSum.values("nationality", "s" => Sum("number"))     # `number` is a base Driver column
    qSum.filter("driver_standings__position__@gte" => 1)
    @test is_fanout(fanout_err(() -> inspect_query(qSum)))

    qAvg = M.Driver.objects
    qAvg.values("nationality", "a" => Avg("number"))
    qAvg.filter("driver_standings__position__@gte" => 1)
    @test is_fanout(fanout_err(() -> inspect_query(qAvg)))

    # CASE A — aggregate the to-many table's OWN column (single to-many) → allowed AND correct.
    qA = M.Driver.objects
    qA.values("driverid", "n" => Count("driver_standings__driverstandingsid"))
    qA.filter("driverid" => did)
    dfA = qA |> DataFrame
    expectedA = M.Driver_standings.objects.filter("driverid" => did).count()
    @test expectedA > 0                                  # guard against a vacuous 0 == 0
    @test nrow(dfA) == 1 && dfA[1, :n] == expectedA       # recomputed value, not just "it ran"

    # CASE A' — related column AND a filter on the SAME relation must NOT raise, and stay correct. The
    #           join is built twice (cache + real); the guard derives from the deduped row_join.
    qAp = M.Driver.objects
    qAp.values("driverid", "n" => Count("driver_standings__driverstandingsid"))
    qAp.filter("driverid" => did, "driver_standings__position__@gte" => 1)
    dfAp = qAp |> DataFrame
    expectedAp = M.Driver_standings.objects.filter("driverid" => did, "position__@gte" => 1).count()
    @test (nrow(dfAp) == 1 ? dfAp[1, :n] : 0) == expectedAp

    # MAX over a to-many column is immune to duplication → allowed AND equals the true max.
    qMax = M.Driver.objects
    qMax.values("driverid", "m" => Max("driver_standings__points"))
    qMax.filter("driverid" => did)
    pts = (M.Driver_standings.objects.filter("driverid" => did).values("points") |> DataFrame).points
    @test (qMax |> DataFrame)[1, :m] == maximum(pts)

    # MIN is exempt too (symmetric to MAX) → allowed AND equals the true min.
    qMin = M.Driver.objects
    qMin.values("driverid", "m" => Min("driver_standings__points"))
    qMin.filter("driverid" => did)
    @test (qMin |> DataFrame)[1, :m] == minimum(pts)

    # distinct=true → renders COUNT(DISTINCT …) and counts the single grouped driver once.
    qDist = M.Driver.objects
    qDist.values("driverid", "n" => Count("driverid", distinct=true))
    qDist.filter("driverid" => did, "driver_standings__position__@gte" => 1)
    @test occursin("COUNT(DISTINCT", inspect_query(qDist)[:sql_text])   # cause: opt-in rendered
    @test (qDist |> DataFrame)[1, :n] == 1

    # COUNT(*) under a to-many join → inflated → raise (cause-checked).
    qStar = M.Driver.objects
    qStar.values("nationality", "n" => Count("*"))
    qStar.filter("driver_standings__position__@gte" => 1)
    @test is_fanout(fanout_err(() -> (qStar |> DataFrame)))

    # n >= 2 — aggregating ONE many-side column while a SECOND to-many relation is also joined still
    #          inflates (the grains multiply), so even the many-side aggregate must raise.
    qN2 = M.Driver.objects
    qN2.values("driverid", "n" => Count("driver_standings__driverstandingsid"))
    qN2.filter("lap_times__lap__@gte" => 1)              # second reverse to-many relation
    @test is_fanout(fanout_err(() -> inspect_query(qN2)))

    # Many-to-many — counting the BASE row while joining an M2M relation inflates → raise; counting the
    # M2M-related table's own column (single to-many) is allowed. Build-level (needs no M2M data).
    qM2M = M.M2m_driver_endorsement_scratch.objects
    qM2M.values("driverref", "n" => Count("id"))
    qM2M.filter("sponsors__name__@icontains" => "x")
    @test is_fanout(fanout_err(() -> inspect_query(qM2M)))

    qM2Mok = M.M2m_driver_endorsement_scratch.objects
    qM2Mok.values("driverref", "n" => Count("sponsors__id"))
    @test fanout_err(() -> inspect_query(qM2Mok)) === nothing   # related-col M2M aggregate is fine

    # Ambiguous — an aggregate over a multi-column expression cannot be attributed to one table, so the
    # guard conservatively raises under a to-many rather than risk a silent wrong number.
    qAmb = M.Driver.objects
    qAmb.values("nationality", "s" => Sum(F("driver_standings__points") + F("driver_standings__wins")))
    qAmb.filter("driver_standings__position__@gte" => 1)
    @test is_fanout(fanout_err(() -> inspect_query(qAmb)))

    # Forward FK (to-one) join present → NOT a fan-out → guard must allow. This is the key
    # discrimination: a to-one join must never be marked to-many. Counts stay correct.
    qFk = M.Result.objects
    qFk.values("constructorid__name", "n" => Count("resultid"))
    qFk.filter("raceid" => 1)
    @test fanout_err(() -> inspect_query(qFk)) === nothing            # to-one join does not trip the guard
    dfFk = qFk |> DataFrame
    @test sum(dfFk.n) == M.Result.objects.filter("raceid" => 1).count()  # per-constructor counts sum to the race total

    # No to-many join (plain aggregate) → unaffected AND correct.
    qPlain = M.Result.objects
    qPlain.values("raceid", "n" => Count("resultid"))
    qPlain.filter("raceid" => 1)
    @test (qPlain |> DataFrame)[1, :n] == M.Result.objects.filter("raceid" => 1).count()
end


# ─────────────────────────────────────────────────────────────────────────────
# #174: the fan-out guard sees a cjoin_on join
# A cjoin_on self-join on a shared, non-unique column (nationality) repeats each driver once per driver
# of the same nationality, so COUNT over the base pk would be inflated: refused. The exemptions return
# the real numbers on a live engine, and a join that pins a key (the pk, or a `unique = true` column)
# is to-one and allowed. Expected counts come from the plain, join-free aggregate.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#174: the fan-out guard sees a to-many cjoin_on" begin
    fanout_err(f) = try; f(); nothing; catch e; e; end
    is_fanout(e)  = e isa PormGError && occursin("fan-out", e.msg) && occursin("cjoin_on", e.msg)
    per_nat(df) = Dict(r.nationality => r.n for r in eachrow(df))

    plain = M.Driver.objects
    plain.values("nationality", "n" => Count("driverid"))
    expected = per_nat(plain |> DataFrame)
    @test any(>(1), values(expected))   # a nationality with two drivers, so the join does multiply

    selfjoin(on) = (q = M.Driver.objects; q.cjoin_on("Driver", alias = "d2", on = on); q)

    q = selfjoin([Joined("d2", "nationality") == F("nationality")])
    q.values("nationality", "n" => Count("driverid"))
    @test is_fanout(fanout_err(() -> (q |> DataFrame)))

    q = selfjoin([Joined("d2", "nationality") == F("nationality")])
    q.values("nationality", "n" => Count("driverid", distinct = true))
    @test per_nat(q |> DataFrame) == expected

    q = selfjoin([Joined("d2", "driverid") == F("driverid")])
    q.values("nationality", "n" => Count("driverid"))
    @test per_nat(q |> DataFrame) == expected

    # A `unique = true` column pins the target as well as the pk does.
    e = M.M2m_driver_endorsement_scratch.objects
    e.cjoin_on("M2m_driver_endorsement_scratch", alias = "e2", on = [Joined("e2", "driverref") == F("driverref")])
    e.values("driverref", "n" => Count("id"))
    @test fanout_err(() -> (e |> DataFrame)) === nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# #696: Cast / output_field type names on a real engine
# The type name is validated and rebuilt before it reaches the SQL, so every accepted spelling must
# still execute and return the right values on both engines — a modifier (`numeric(10,2)`), a
# multi-word name (`double precision`), a field object, and `Case`'s `default=` bind cast. A hostile
# string is refused before any SQL is sent.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#696: Cast and output_field type names execute on both engines" begin
    q = M.Result.objects
    q.values(
        "resultid",
        "points",
        # #1040: a float cast to a scaled numeric is refused (PostgreSQL rounds to the scale, SQLite
        # keeps every digit); a whole number has nothing to round, so the modifier still executes.
        "p_2dp" => Cast(Round("points"), "numeric(10,2)"),
        "p_dbl" => Cast("points", "double precision"),
        # #1028: a float cast to an integer is refused; `Round` first reads the same on both engines.
        "p_int" => Cast(Round("points"), PormG.Models.IntegerField()),
        "is_win" => Case([When("positionorder" => 1, then = 1)]; default = 0,
                         output_field = PormG.Models.IntegerField()),
    )
    q.filter("raceid" => 1)
    q.order_by("resultid")
    df = q |> DataFrame
    @test size(df, 1) == M.Result.objects.filter("raceid" => 1).count()
    # The cast values agree with the stored float; the integer is the float rounded half away from
    # zero, on both engines (#1028).
    @test all(Float64(r.p_2dp) == round(r.points, RoundNearestTiesAway) for r in eachrow(df))
    @test all(isapprox(Float64(r.p_dbl), r.points) for r in eachrow(df))
    @test all(Int(r.p_int) == round(Int, r.points, RoundNearestTiesAway) for r in eachrow(df))
    # Exactly one winner in race 1: the CASE and its bind-cast default both executed.
    @test sum(Int.(df.is_win)) == 1

    # Refused while the expression is built — nothing reaches the database.
    @test_throws PormG.InvalidValueError Cast("points", "int); DROP TABLE result; --")
    @test_throws PormG.InvalidValueError Coalesce("points", Value(0); output_field = "integer OR TRUE")
end

# ─────────────────────────────────────────────────────────────────────────────
# #808: a column in a CASE branch executes — a conditional SUM over real 2009 results.
# `then = F("points")` renders the branch as the column (nothing bound), so the SUM is each driver's
# points in the races they won; it is cross-checked against a plain `Sum` over the winning rows, which
# involves no CASE at all. The `then = F("points") * 2` twin binds its `2` between the WHEN value and
# the ELSE value — SQLite binds positionally, so a misfiled value would change every total.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#808: then = F(...) in a conditional aggregate executes" begin
    q = M.Result.objects
    q.filter("raceid__year" => 2009)
    q.values(
        "driverid__surname",
        "win_pts"    => Sum(Case([When("positionorder" => 1, then = F("points"))], default = 0)),
        "win_pts_x2" => Sum(Case([When("positionorder" => 1, then = F("points") * 2)], default = 0)),
    )
    got = Dict(r[:driverid__surname] => (Float64(r[:win_pts]), Float64(r[:win_pts_x2])) for r in q.list())

    # Independent answer: the same totals from the winning rows alone.
    chk = M.Result.objects
    chk.filter("raceid__year" => 2009, "positionorder" => 1)
    chk.values("driverid__surname", "pts" => Sum("points"))
    expected = Dict(r[:driverid__surname] => Float64(r[:pts]) for r in chk.list())

    @test !isempty(expected)
    @test all(got[k] == (v, 2v) for (k, v) in expected)
    # Every driver without a win went through the ELSE branch only.
    @test all(v == (0.0, 0.0) for (k, v) in got if !haskey(expected, k))
end

@testset "Aggregates over a BooleanField (#953)" begin
    # Logic: `Max`/`Min` over a boolean answer "any true" / "all true" on both engines — `BOOL_OR` /
    # `BOOL_AND` on PostgreSQL, which has no max(boolean), and `MAX`/`MIN` over SQLite's 0/1 — and
    # read back as a `Bool`. `Sum`/`Avg` are refused at build on both engines.
    # Why: before #953 both rendered `MAX(col)`, which PostgreSQL rejected when it ran, while SQLite
    # answered; the same query worked on one engine only.
    # Its own rows, under a marker, so the shared New_join_position fixture (test_cjoin.jl) is untouched.
    rows = ("s183-a" => [true, true], "s183-b" => [true, false, missing], "s183-c" => [false, false])
    purge() = (q = M.New_join_position.objects; q.filter("description__@startswith" => "s183-"); q.exists() && q.delete())
    purge()
    try
        for (label, flags) in rows, flag in flags
            M.New_join_position.objects.create("description" => label, "boolean_field" => flag)
        end
        q = M.New_join_position.objects
        q.filter("description__@startswith" => "s183-")
        q.values(
            "description",
            "any_b"   => Max("boolean_field"),
            "all_b"   => Min("boolean_field"),
            "n_true"  => Sum(When("boolean_field" => true, then = 1, otherwise = 0)),
            "share"   => Avg(When("boolean_field" => true, then = 1, otherwise = 0)),
            "any_c"   => Case([When(Max("boolean_field"), then = 1)], default = 0),
        )
        got = Dict(r[:description] => r for r in q.list())
        @test Set(keys(got)) == Set(first.(rows))
        # Independent answer: Julia's own any/all over the non-NULL flags each group was given.
        for (label, flags) in rows
            vals = collect(skipmissing(flags))
            @test got[label][:any_b] === any(vals)
            @test got[label][:all_b] === all(vals)
            # The documented spellings for a sum and a mean: a NULL flag counts as not true.
            @test got[label][:n_true] == count(vals)
            @test Float64(got[label][:share]) ≈ count(vals) / length(flags)
            @test got[label][:any_c] == (any(vals) ? 1 : 0)
        end

        # The alias filters in HAVING, against the same aggregate.
        h = M.New_join_position.objects
        h.filter("description__@startswith" => "s183-")
        h.values("description", "any_b" => Max("boolean_field"))
        h.filter("any_b" => true)
        @test Set(r[:description] for r in h.list()) == Set(["s183-a", "s183-b"])

        for agg in (Sum("boolean_field"), Avg("boolean_field"))
            r = M.New_join_position.objects
            r.filter("description__@startswith" => "s183-")
            r.values("description", "x" => agg)
            err = @test_throws PormG.QueryBuildError r.list()
            @test occursin("over a boolean is not supported", sprint(showerror, err.value))
        end
    finally
        purge()
    end
end

@testset "Boolean-valued expressions read back as a Bool (#965)" begin
    # Logic: a BooleanField column, and every expression the build types as a boolean, reads back as
    # a `Bool` on both engines: the column itself (`values`, a wildcard read, `DataFrame`, the row
    # `create` returns), a comparison, `Cast(…, "boolean")`, `Coalesce`, `Lag` over a boolean, a `Case`
    # of Bool branches, and `Coalesce(Max(flag), false)` per group. `Max` of a boolean `Case` renders
    # `BOOL_OR` on PostgreSQL.
    # Why: before #965 only #953's `Max`/`Min` carried the boolean kind, so SQLite returned the 0/1 it
    # stores, even for the plain column, while PostgreSQL returned a `Bool`; and `Max` of a boolean
    # `Case` failed on PostgreSQL as `max(boolean)`. Each assertion is `===` or an `isa Bool`, so a
    # 0/1 fails it.
    # Its own rows, under a marker, so the shared New_join_position fixture (test_cjoin.jl) is untouched.
    # `result` is 0/1/NULL only: SQLite's CAST AS BOOLEAN keeps any other integer as it is.
    rows = (("s189-a", true, 1), ("s189-a", false, 0), ("s189-b", missing, 1), ("s189-b", false, missing))
    purge() = (q = M.New_join_position.objects; q.filter("description__@startswith" => "s189-"); q.exists() && q.delete())
    purge()
    try
        created = [M.New_join_position.objects.create("description" => label, "boolean_field" => flag, "result" => result)
                   for (label, flag, result) in rows]
        # The row `create` hands back is read through the same table.
        @test [c[:boolean_field] for c in created] isa Vector{<:Union{Bool,Missing}}
        @test isequal([c[:boolean_field] for c in created], [r[2] for r in rows])

        # The column itself, against the flags written: projected, wildcard, and as a DataFrame column.
        written = [r[2] for r in rows]
        base = () -> (b = M.New_join_position.objects; b.filter("description__@startswith" => "s189-"); b.order_by("id"); b)
        p = base(); p.values("boolean_field")
        @test all(r -> r[:boolean_field] === missing || r[:boolean_field] isa Bool, p.list())
        @test isequal([r[:boolean_field] for r in p.list()], written)
        @test isequal([r[:boolean_field] for r in base().list()], written)
        @test all(r -> r[:boolean_field] === missing || r[:boolean_field] isa Bool, base().list())
        @test all(v -> v === missing || v isa Bool, (base() |> DataFrame).boolean_field)
        bool_case = () -> Case([When("result" => 1, then = true)], default = false)
        q = M.New_join_position.objects
        q.filter("description__@startswith" => "s189-")
        q.values(
            "id", "boolean_field", "result",
            "positive" => F("result") > 0,
            "cast"     => Cast("result", "boolean"),
            "flag_or"  => Coalesce("boolean_field", false),
            "previous" => Lag("boolean_field", over = WindowOver(order_by = ["id"])),
            "case_b"   => bool_case(),
        )
        q.order_by("id")
        got = q.list()
        @test length(got) == length(rows)
        # Independent answer: Julia's own value of each expression over the row's stored columns.
        for (i, r) in enumerate(got)
            res, flag = r[:result], r[:boolean_field]
            @test r[:positive] === (ismissing(res) ? missing : res > 0)
            @test r[:cast] === (ismissing(res) ? missing : res != 0)
            @test flag === written[i]
            @test r[:flag_or] === coalesce(written[i], false)
            @test r[:previous] === (i == 1 ? missing : written[i - 1])
            @test r[:case_b] === coalesce(res == 1, false)
        end

        g = M.New_join_position.objects
        g.filter("description__@startswith" => "s189-")
        g.values("description", "any_b" => Coalesce(Max("boolean_field"), false), "any_case" => Max(bool_case()))
        grouped = Dict(r[:description] => r for r in g.list())
        @test grouped["s189-a"][:any_b] === true
        @test grouped["s189-b"][:any_b] === false
        @test grouped["s189-a"][:any_case] === true
        @test grouped["s189-b"][:any_case] === true

        # A projected `Exists(...)`: does the row's group hold a true flag?
        flagged = M.New_join_position.objects
        flagged.filter("description" => PormG.QueryBuilder.OuterRef("description"), "boolean_field" => true)
        e = base()
        e.values("description", "has_true" => PormG.QueryBuilder.Exists(flagged))
        @test [(r[:description], r[:has_true]) for r in e.list()] ==
              [(label, label == "s189-a") for (label, _, _) in rows]
        @test all(r -> r[:has_true] isa Bool, e.list())

        # A sum of a boolean `Case` is refused at build on both engines, as #953 refuses `Sum(flag)`.
        s = M.New_join_position.objects
        s.filter("description__@startswith" => "s189-")
        s.values("description", "n" => Sum(bool_case()))
        err = @test_throws PormG.QueryBuildError s.list()
        @test occursin("over a boolean is not supported", sprint(showerror, err.value))
    finally
        purge()
    end
end

@testset "A column projected after a When on it keeps its read type (#979)" begin
    # Logic: a column projected after a `Case(When(<same column> …))` projection reads back with the
    # type it has projected alone: a `BooleanField` as a `Bool`, a `DateField` as a `Date`, on the
    # base model and across a foreign key.
    # Why: the `When` condition renders the bare column into the projection memo under the column's
    # own name, and the projection reused that entry without recording a read kind, so SQLite handed
    # back the stored value: 0/1 for the flag, the date's text. `isa Bool` / `isa Date` fail on either.
    # Its own rows, under a marker, so the shared New_join_position fixture (test_cjoin.jl) is untouched.
    rows = (("s190-979", true), ("s190-979", false), ("s190-979", missing))
    purge() = (q = M.New_join_position.objects; q.filter("description" => "s190-979"); q.exists() && q.delete())
    purge()
    try
        for (label, flag) in rows
            M.New_join_position.objects.create("description" => label, "boolean_field" => flag)
        end
        q = M.New_join_position.objects
        q.filter("description" => "s190-979")
        q.values("c" => Case([When("boolean_field" => true, then = 1)], default = 0), "boolean_field")
        q.order_by("id")
        got = q.list()
        # `===` per row, not `isequal` over the vectors: `isequal(1, true)` holds, so a 0/1 would pass.
        @test length(got) == length(rows)
        for (r, (_, flag)) in zip(got, rows)
            @test r[:boolean_field] === flag
        end
        @test [r[:c] for r in got] == [1, 0, 0]
    finally
        purge()
    end

    # The F1 fixture, read-only: race 1000 is the 2018 Hungarian GP, race 1100 the 2023 Australian GP.
    hungary = Date(2018, 7, 29)
    r = M.Race.objects
    r.filter("raceid__@in" => [1000, 1100])
    r.values("raceid", "c" => Case([When("date" => hungary, then = 1)], default = 0), "date")
    r.order_by("raceid")
    races = r.list()
    @test all(x -> x[:date] isa Date, races)
    @test [x[:date] for x in races] == [hungary, Date(2023, 4, 2)]
    @test [x[:c] for x in races] == [1, 0]

    j = M.Result.objects
    j.filter("raceid__@in" => [1000, 1100])
    j.values("resultid", "c" => Case([When("raceid__date" => hungary, then = 1)], default = 0), "raceid__date")
    j.order_by("resultid")
    joined = j.list()
    @test !isempty(joined)
    @test all(x -> x[:raceid__date] isa Date, joined)
    @test all(x -> x[:c] == (x[:raceid__date] == hungary ? 1 : 0), joined)
    # The same column projected alone, which always rendered and so was always typed.
    alone = M.Result.objects
    alone.filter("raceid__@in" => [1000, 1100])
    alone.values("resultid", "raceid__date")
    alone.order_by("resultid")
    @test [x[:raceid__date] for x in joined] == [x[:raceid__date] for x in alone.list()]
end

@testset "#972: @isnull and @range after a transform execute on both engines" begin
    # `"date__@year__@isnull"` and `"date__@year__@range"` were refused as "ISNULL / BETWEEN is not a
    # supported operator" before the build reached the database; they render the transform's own
    # `IS [NOT] NULL` / `BETWEEN` now. The unit suite pins the SQL; this runs it, against expected
    # counts that do not come from the transform.
    #
    # `sprint_date` is NULL on every race without a sprint, so a date part of it is NULL on exactly
    # those rows — the bare column's own `@isnull` is the independent count. The guard below keeps
    # that from passing vacuously on a fixture with no NULLs.
    @test M.Race.objects.filter("sprint_date__@isnull" => true).count() > 0
    @test M.Race.objects.filter("sprint_date__@isnull" => false).count() > 0
    @test M.Race.objects.filter("start_at__@isnull" => true).count() > 0
    @test M.Race.objects.filter("start_at__@isnull" => false).count() > 0
    for polarity in (true, false)
        bare = M.Race.objects.filter("sprint_date__@isnull" => polarity).count()
        @test M.Race.objects.filter("sprint_date__@year__@isnull" => polarity).count() == bare
        @test M.Race.objects.filter("sprint_date__@yyyy_mm__@isnull" => polarity).count() == bare
        @test M.Race.objects.filter("start_at__@hour__@isnull" => polarity).count() ==
              M.Race.objects.filter("start_at__@isnull" => polarity).count()
        # #997: the two labels too, refused until their PostgreSQL arm stopped reading `'-Q'`.
        @test M.Race.objects.filter("sprint_date__@yyyy_q__@isnull" => polarity).count() == bare
        @test M.Race.objects.filter("sprint_date__@yyyy_quad__@isnull" => polarity).count() == bare
    end

    # The range, against the years counted in Julia from the dates themselves. The date's text is
    # read rather than its type, so the count does not depend on what each engine hands back.
    years = [parse(Int, first(string(r[:date]), 4)) for r in M.Race.objects.values("date").list()]
    in_90s = count(y -> 1990 <= y <= 1999, years)
    @test in_90s > 0
    @test M.Race.objects.filter("date__@year__@range" => [1990, 1999]).count() == in_90s
    @test M.Race.objects.filter("date__@year__@nrange" => [1990, 1999]).count() == length(years) - in_90s
end

@testset "#955: transforms read a timestamp in UTC on both engines" begin
    # The contract: `@hour`, `@date` and `@day` over a `DateTimeField` are the UTC hour, date and day,
    # on both engines. SQLite stores the UTC text; PostgreSQL reads a `timestamptz` in the session
    # time zone, which both drivers open as UTC. The expectations come from the instant itself, read
    # back and converted in Julia, not from another transform.
    to_utc(z) = z isa TimeZones.ZonedDateTime ? DateTime(TimeZones.astimezone(z, TimeZones.tz"UTC")) : DateTime(z)
    q = M.Race.objects
    q.filter("start_at__@isnull" => false)
    q.values("raceid", "start_at", "h" => "start_at__@hour", "d" => "start_at__@date", "dy" => "start_at__@day")
    q.order_by("raceid")
    rows = q.list(:dict)
    @test length(rows) > 100
    for r in rows
        utc = to_utc(r[:start_at])
        @test r[:h] == hour(utc)
        @test string(r[:d]) == string(Date(utc))
        @test r[:dy] == day(utc)
    end

    # PostgreSQL only (engine mechanics, #1179: a session time zone is the server's setting; SQLite
    # has none): the session really is UTC, and overriding it is what moves the answer — the
    # divergence the docs warn about. `SET LOCAL` in a transaction pins every statement to the one
    # connection the zone was set on and resets at COMMIT, so nothing leaks back into the pool
    # (the #114 pattern in `test_bulk_copy.jl`).
    settings = PormG.config[PORMG_DB_FOLDER]
    if only_on(:postgres, "the session TimeZone setting is PostgreSQL's")
        session_zone() = (PormG.ConnectionPool.fetch(settings,
            "SELECT current_setting('TimeZone') AS tz;") |> DataFrame)[1, :tz]
        @test session_zone() == "UTC"
        r = first(rows)
        local_hour = hour(TimeZones.astimezone(TimeZones.ZonedDateTime(to_utc(r[:start_at]), TimeZones.tz"UTC"),
                                               TimeZones.tz"America/Sao_Paulo"))
        @test local_hour != r[:h]   # the probe can tell the two zones apart
        PormG.run_in_transaction(settings) do
            PormG.ConnectionPool.fetch(settings, "SET LOCAL TIME ZONE 'America/Sao_Paulo';")
            @test session_zone() == "America/Sao_Paulo"
            hq = M.Race.objects
            hq.filter("raceid" => r[:raceid])
            hq.values("h" => "start_at__@hour")
            @test only(hq.list(:dict))[:h] == local_hour
        end
        @test session_zone() == "UTC"
    end
end

@testset "#997: @yyyy_q / @yyyy_quad read NULL for a NULL date on both engines" begin
    # PostgreSQL's `CONCAT` skipped the NULL year and month and returned `"-Q"` for a race without a
    # sprint, where SQLite returned NULL. The expected labels are computed in Julia from the date's
    # own text, so a renderer that returned `"-Q"`, or the wrong period, fails here.
    q = M.Race.objects
    q.values("raceid", "sprint_date", "q" => "sprint_date__@yyyy_q", "quad" => "sprint_date__@yyyy_quad")
    df = q |> DataFrame
    @test any(ismissing, df.sprint_date)
    @test !all(ismissing, df.sprint_date)
    expected(date, months) = ismissing(date) ? missing :
        (d = Dates.Date(string(date)[1:10]); "$(Dates.year(d))-Q$(cld(Dates.month(d), months))")
    wrong = [r.raceid for r in eachrow(df) if
             !isequal(r.q, expected(r.sprint_date, 3)) || !isequal(r.quad, expected(r.sprint_date, 4))]
    @test isempty(wrong)
end

@testset "#1006: Concat skips a NULL operand on both engines" begin
    # PostgreSQL's `CONCAT` skipped a NULL operand and SQLite's `||` made the whole result NULL, so a
    # driver with no `number` read "# Senna" on one engine and `missing` on the other. Both skip it
    # now, as Django does. The expected text is built in Julia from the columns themselves, so the
    # same assertion holds on both engines.
    q = M.Driver.objects
    q.values("driverid", "number", "surname",
             "label" => Concat(Value("#"), "number", Value(" "), "surname"),
             "alone" => Concat(["number"]),
             "car" => Case(When("number__@isnull" => false, then = Concat(Value("#"), "number"))))
    df = q |> DataFrame
    @test any(ismissing, df.number)
    @test !all(ismissing, df.number)
    num(n) = ismissing(n) ? "" : string(n)
    wrong = [r.driverid for r in eachrow(df) if !isequal(r.label, "#" * num(r.number) * " " * r.surname)]
    @test isempty(wrong)
    # One operand is text too, never a number and never NULL: SQLite has no `||` to convert it.
    @test all(v -> v isa AbstractString, df.alone)
    @test isempty([r.driverid for r in eachrow(df) if !isequal(r.alone, num(r.number))])
    # The documented way back to a NULL: a `Case` with no matching branch.
    wrong_car = [r.driverid for r in eachrow(df) if
                 !isequal(r.car, ismissing(r.number) ? missing : "#" * num(r.number))]
    @test isempty(wrong_car)
end

# ─────────────────────────────────────────────────────────────────────────────
# Concat: a boolean, float or decimal operand is explicit intent, refused on every engine (#1027, #1147)
# PostgreSQL's CONCAT writes `t` / `25` / `3.00` where SQLite's `||` writes `1` / `25.0` / `3`: the query
# does not say which text it means, so each engine refuses it and asks for the explicit spelling. The
# #1006 test above uses `Driver.number`, an integer, which every engine writes the same. Here a
# FloatField (`Result.points`) and a BooleanField (`New_join_position.boolean_field`) are refused
# against the live schema, and the two documented escapes are checked against Julia: a `Case` for a
# yes/no, and a cast to text, which writes the engine's own text of the number.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1027: Concat refuses a Bool, Float or Decimal operand on every engine; a cast to text says it" begin
    # The refusal itself, not any `QueryBuildError`: a renamed field would raise one too.
    refusal(f) = try f(); nothing catch e; e end
    is_1027(e) = e isa PormG.QueryBuildError && occursin("#1027", sprint(showerror, e))
    # A float column, through a join as the docs write it.
    q = M.Result.objects
    q.values("x" => Concat("driverid__driverref", Value("-"), "points"))
    @test is_1027(refusal(() -> q |> DataFrame))
    # A boolean column.
    q = M.New_join_position.objects
    q.values("x" => Concat("description", Value(": "), "boolean_field"))
    @test is_1027(refusal(() -> q |> DataFrame))
    # A float literal is refused before any query exists.
    @test is_1027(refusal(() -> Concat("driverref", Value("-"), 1.5)))

    # The escapes. A `Case` names the two texts, so the value is the same string on both engines; a
    # cast to text writes the engine's own text of the number. Both checked in Julia against the
    # projected points column.
    q = M.Result.objects
    q.filter("raceid" => 18)
    q.values("resultid", "driverid__driverref", "points",
             "outcome" => Concat("driverid__driverref", Value(": "),
                                 Case(When("points__@gt" => 0, then = Value("scored")), default = "no points")),
             "label" => Concat("driverid__driverref", Value("-"), Cast("points", "text")))
    df = q |> DataFrame
    @test nrow(df) > 0
    @test any(>(0), df.points) && any(==(0), df.points)   # both branches are exercised
    wrong = [r.resultid for r in eachrow(df) if
             r.outcome != r.driverid__driverref * ": " * (r.points > 0 ? "scored" : "no points")]
    @test isempty(wrong)
    # `10` on PostgreSQL, `10.0` on SQLite: the same number, read back from either text.
    prefix(r) = r.driverid__driverref * "-"
    wrong = [r.resultid for r in eachrow(df) if
             !startswith(r.label, prefix(r)) || parse(Float64, r.label[ncodeunits(prefix(r)) + 1:end]) != r.points]
    @test isempty(wrong)
end

# ─────────────────────────────────────────────────────────────────────────────
# Cast to text or an integer: refused on the engine that departs from the meaning (#1028, #1147)
# Measured on PostgreSQL 16.15 and SQLite 3.45.1: a boolean cast to text means 'true'/'false' and
# SQLite writes '1'; a fraction cast to an integer means the nearest integer and SQLite's cast
# truncates (`1.5` → `1`). SQLite departs from both, so it refuses them and PostgreSQL builds them; the
# values PostgreSQL returns are checked against Julia. A float's text ('10' or '10.0') is the same value
# written two ways: it builds on both. `Concat` over a timestamp, an interval or a JSON document is
# explicit intent, refused on every engine.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1028: a cast SQLite computes differently is refused there and builds on PostgreSQL" begin
    engine = engine_key()   # `departs[engine]` has no fallback: a backend added later states its row (#1179)
    # This test's own oracle, per engine and per cast: MySQL's cast of a fraction to an integer rounds it,
    # and it writes a boolean as the `1` / `0` it stores (engine_departures.jl).
    int_departs = (sqlite = true, postgres = false, mysql = false)
    bool_departs = (sqlite = true, postgres = false, mysql = true)
    refusal(f) = try f(); nothing catch e; e end
    is_1028(e) = e isa PormG.QueryBuildError && occursin("#1028", sprint(showerror, e))
    # Race 2, the 2009 Malaysian GP, scored half points: the fractional rows are exercised.
    points(expr) = () -> (q = M.Result.objects; q.filter("raceid" => 2); q.values("resultid", "points", "x" => expr); q |> DataFrame)
    race(expr) = () -> (q = M.Race.objects; q.filter("raceid" => 1); q.values("x" => expr); q |> DataFrame)
    # A fraction cast to an integer, directly and through an output_field.
    for expr in (Cast("points", PormG.Models.IntegerField()), Greatest("points", 0; output_field = "integer"))
        if int_departs[engine]
            @test is_1028(refusal(points(expr)))
        else
            df = points(expr)()
            @test any(p -> !isinteger(p), df.points)
            # PostgreSQL's `float8` → `integer` and MySQL's `DOUBLE` → `SIGNED` both round half to even
            # (measured on 8.4: `0.5` → `0`, `2.5` → `2`; its `DECIMAL` cast rounds half away instead).
            @test isempty([r.resultid for r in eachrow(df) if r.x != round(Int, max(r.points, 0), RoundNearest)])
        end
    end
    # A boolean cast to text, over its own rows under a marker (true, false and NULL). It read whatever rows the
    # shared New_join_position table held, and passed on the row an earlier file left there (#1946).
    purge_1028() = (q = M.New_join_position.objects; q.filter("description__@startswith" => "s1028-"); q.exists() && q.delete())
    purge_1028()
    try
        for (label, flag) in ("s1028-true" => true, "s1028-false" => false, "s1028-null" => nothing)
            M.New_join_position.objects.create("description" => label, "boolean_field" => flag)
        end
        bool_text = () -> (q = M.New_join_position.objects; q.filter("description__@startswith" => "s1028-");
                           q.values("id", "boolean_field", "x" => Cast("boolean_field", "text")); q |> DataFrame)
        if bool_departs[engine]
            @test is_1028(refusal(bool_text))
        else
            df = bool_text()
            @test nrow(df) == 3
            @test isempty([r.id for r in eachrow(df) if !isequal(r.x, ismissing(r.boolean_field) ? missing : string(r.boolean_field))])
        end
    finally
        purge_1028()
    end
    # A float cast to text builds on every engine: its own text of the same number.
    df = points(Cast("points", PormG.Models.CharField()))()
    @test isempty([r.resultid for r in eachrow(df) if parse(Float64, r.x) != r.points])
    # A timestamp, an interval and a JSON document in `Concat`: refused on every engine.
    is_concat(e) = e isa PormG.QueryBuildError && occursin("Concat", sprint(showerror, e)) && occursin("#1028", sprint(showerror, e))
    @test is_concat(refusal(race(Concat(Value("|"), "start_at"))))
    @test is_concat(refusal(() -> (q = M.Lap_times.objects; q.filter("raceid" => 841); q.values("x" => Concat(Value("|"), "time")); q |> DataFrame)))
    @test is_concat(refusal(() -> (q = M.Field_validation_scratch.objects; q.values("x" => Concat(Value("|"), "payload")); q |> DataFrame)))
    # A CTE column built from `Sum("points")` is a float to Concat: the CTE model types it as the float
    # it means (#1218), and the message names that field (#1034 phase 3 step 2c).
    q = M.Driver.objects
    body = M.Result.objects
    body.values("driverid", "total" => Sum("points"))
    q.with("c" => body, join_field = "driverid" => "driverid")
    q.values("x" => Concat("driverref", Value("-"), CTE("c", "total")))
    err = refusal(() -> q |> DataFrame)
    @test err isa PormG.QueryBuildError && occursin("the FloatField `CTE(\"c\", \"total\")`", sprint(showerror, err))

    # The integer escape: every rounding function reads what Julia computes, on every engine.
    q = M.Result.objects
    q.filter("raceid__@lte" => 50)
    q.values("resultid", "points",
             "r" => Cast(Round("points"), PormG.Models.IntegerField()),
             "f" => Cast(Floor("points"), PormG.Models.IntegerField()),
             "c" => Cast(Ceil("points"), PormG.Models.IntegerField()))
    df = q |> DataFrame
    @test any(p -> !isinteger(p), df.points)   # the fractional rows are exercised
    wrong = [r.resultid for r in eachrow(df) if
             (r.r, r.f, r.c) != (round(Int, r.points, RoundNearestTiesAway), floor(Int, r.points), ceil(Int, r.points))]
    @test isempty(wrong)
    # The timestamp escape: race 1's start, named in a format both engines write.
    df = race(Concat(Value("|"), ToChar("start_at", "YYYY-MM-DD HH:MI:SS")))()
    @test df[1, :x] == "|2009-03-29 06:00:00"
end

# ─────────────────────────────────────────────────────────────────────────────
# Cast to a scaled numeric: refused on SQLite, which keeps the digits the scale rounds away (#1040)
# Measured on PostgreSQL 16.15 and SQLite 3.45.1: `Cast(points, "numeric(10,0)")` is 2 for 1.5 on one
# and 1.5 on the other. The cast means the value rounded to the scale, so SQLite refuses it and
# PostgreSQL builds it: its values are checked against Julia's rounding, half away from zero. The
# escapes (an unscaled `numeric`, a whole number before a scaled cast) build on every engine.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1040: a cast to numeric(p, s) is refused on SQLite and rounds on PostgreSQL" begin
    engine = engine_key()   # `departs[engine]` has no fallback: a backend added later states its row (#1179)
    departs = (sqlite = true, postgres = false, mysql = false)
    refusal(f) = try f(); nothing catch e; e end
    is_1040(e) = e isa PormG.QueryBuildError && occursin("#1040", sprint(showerror, e))
    proj(expr) = () -> (q = M.Result.objects; q.filter("raceid" => 2); q.values("resultid", "points", "x" => expr); q |> DataFrame)
    for (expr, scale) in ((Cast("points", "numeric(10,0)"), 0), (Coalesce("points", 0; output_field = "numeric(10,1)"), 1))
        if departs[engine]
            @test is_1040(refusal(proj(expr)))
        else
            df = proj(expr)()
            @test any(p -> !isinteger(p), df.points)
            @test isempty([r.resultid for r in eachrow(df) if Float64(r.x) != round(r.points, RoundNearestTiesAway; digits = scale)])
        end
    end
    text_cast = () -> (q = M.Driver.objects; q.filter("driverid" => 1); q.values("x" => Cast("driverref", "numeric(10,2)")); q |> DataFrame)
    departs[engine] && @test is_1040(refusal(text_cast))
    # Rounding to the scale first is the escape (#1061): `Round("points", 2)` has at most 2 places.
    @test refusal(proj(Cast(Round("points", 2), "numeric(10,2)"))) === nothing

    # The escapes, over race 2 (the 2009 Malaysian GP, half points): the fractional rows are exercised.
    q = M.Result.objects
    q.filter("raceid" => 2)
    q.values("resultid", "points",
             "plain" => Cast("points", "numeric"),
             "whole" => Cast(Round("points"), "numeric(10,0)"),
             "floor" => Cast(Floor("points"), "numeric(10,2)"))
    df = q |> DataFrame
    @test any(p -> !isinteger(p), df.points)
    wrong = [r.resultid for r in eachrow(df) if
             (Float64(r.plain), Float64(r.whole), Float64(r.floor)) !=
             (r.points, round(r.points, RoundNearestTiesAway), floor(r.points))]
    @test isempty(wrong)
end

# ─────────────────────────────────────────────────────────────────────────────
# A cast that overflows on a row raises 22003 on every engine, on those rows only (#1110)
# `Cast("driverid", "numeric(2,0)")` holds drivers 1–99 and overflows from 100. PostgreSQL raises
# "numeric field overflow" (SQLSTATE 22003) when the query runs; SQLite returned 100, 101, … as they
# were, and now raises the same `StatementError` as it reads the row (`Dialect._parse_sqlite_decimal`).
# MySQL's `DECIMAL(2,0)` clamps them to 99 with only a warning, so it computes the cast at `DECIMAL(65,0)`
# and raises the same error as it reads the row (`Dialect._parse_mysql_declared_decimal`, #1130).
# Projected alone, under a CTE and in a `Subquery`, through `list()` and `DataFrame`. The drivers below
# 100 read the same `Decimal` on every engine, checked against the `driverid` column itself.
# Expected SQL, PostgreSQL: ("Tb"."driverid")::numeric(2,0); SQLite: CAST("Tb"."driverid" AS NUMERIC(2,0));
# MySQL: CAST(`Tb`.`driverid` AS DECIMAL(65,0)).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1110: a numeric(p, s) cast that overflows on a row raises 22003 on every engine" begin
    cast() = Cast("driverid", "numeric(2,0)")
    overflow(f) = (e = try f(); nothing catch err; err end; e isa PormG.StatementError && e.sqlstate == "22003")
    alone(lookup) = () -> (q = M.Driver.objects; q.filter(lookup); q.values("driverid", "x" => cast()); q)
    function cte(lookup)
        return () -> begin
            q = M.Driver.objects
            q.with("g" => M.Driver.objects.values("driverid", "v" => cast()),
                   join_field = "driverid" => "driverid", join_type = "INNER")
            q.filter(lookup)
            q.values("driverid", "x" => "g__v")
            q
        end
    end
    function sub(lookup)
        return () -> begin
            inner = M.Driver.objects
            inner.filter("driverid" => PormG.QueryBuilder.OuterRef("driverid"))
            inner.values("t" => cast())
            q = M.Driver.objects
            q.filter(lookup)
            q.values("driverid", "x" => PormG.QueryBuilder.Subquery(inner))
            q
        end
    end

    # The issue's query, on the drivers that overflow: both engines raise, whatever the terminal.
    for (ctx, build) in (("alone", alone), ("cte", cte), ("subquery", sub))
        @testset "$ctx: driverid >= 100 overflows" begin
            @test overflow(() -> build("driverid__@gte" => 100)().list())
            @test overflow(() -> build("driverid__@gte" => 100)() |> DataFrame)
        end
    end
    @test !occursin("100", sprint(showerror, try alone("driverid" => 100)().list() catch e; e end))   # #971

    # The drivers that fit read back the same values on both engines, as `Decimal`s.
    for (ctx, build) in (("alone", alone), ("subquery", sub))
        @testset "$ctx: driverid < 100 reads the driverid" begin
            df = build("driverid__@lt" => 100)() |> DataFrame
            @test nrow(df) == 99
            @test all(x -> x isa PormG.QueryBuilder.Decimals.Decimal, df.x)
            @test all(r -> r.x == r.driverid, eachrow(df))
            rows = build("driverid__@lt" => 100)().list()
            @test all(r -> r[:x] isa PormG.QueryBuilder.Decimals.Decimal && r[:x] == r[:driverid], rows)
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# An integer cast that a row overflows raises 22003 on every engine, on those rows only (#1356)
# `Cast(driverid * 100000000, "integer")` holds drivers 1–21 (2.1e9) and overflows from 22; `smallint`
# over `driverid * 1000` holds 1–32 and overflows from 33. PostgreSQL raises 22003 itself. MySQL's
# `SIGNED` is 64-bit and returned the value, and SQLite applies no range below 64 bits: each now renders
# the range guard (`Dialect.integer_cast_guard_sql`) and raises 22003 on the row, in a projection, under a
# CTE, in a `Subquery` and in a filter. A `bigint` past 64 bits raises on PostgreSQL and MySQL; SQLite
# saturates it to the largest integer, which no guard can tell from a real one (documented in backends.md).
# #1405: `Coalesce`, `Greatest`, `Least` and `Case` with the same integer `output_field` render the same guard over
# the whole function and raise the same, in the same places; before, MySQL and SQLite returned the number.
# Expected SQL, PostgreSQL: (("Tb"."driverid" * $1::bigint))::integer; MySQL:
# CAST(IF(CAST((`Tb`.`driverid` * ?) AS SIGNED) BETWEEN -2147483648 AND 2147483647, …) AS SIGNED);
# SQLite: CASE WHEN CAST(("Tb"."driverid" * ?) AS INTEGER) BETWEEN -2147483648 AND 2147483647 THEN … END.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1356: an integer cast that a row overflows raises 22003 on every engine" begin
    overflow(f) = (e = try f(); nothing catch err; err end; e isa PormG.StatementError && e.sqlstate == "22003")
    alone(cast, lookup) = () -> (q = M.Driver.objects; q.filter(lookup); q.values("driverid", "x" => cast()); q)
    function cte(cast, lookup)
        return () -> begin
            q = M.Driver.objects
            q.with("g" => M.Driver.objects.values("driverid", "v" => cast()),
                   join_field = "driverid" => "driverid", join_type = "INNER")
            q.filter(lookup)
            q.values("driverid", "x" => "g__v")
            q
        end
    end
    function sub(cast, lookup)
        return () -> begin
            inner = M.Driver.objects
            inner.filter("driverid" => PormG.QueryBuilder.OuterRef("driverid"))
            inner.values("t" => cast())
            q = M.Driver.objects
            q.filter(lookup)
            q.values("driverid", "x" => PormG.QueryBuilder.Subquery(inner))
            q
        end
    end
    # #1405: a declared `output_field` names the same type and means the same thing, so it raises the same.
    casts(type, factor) = (
        "Cast"     => () -> Cast(F("driverid") * factor, type),
        "Coalesce" => () -> Coalesce(F("driverid") * factor, 0; output_field = type),
        "Greatest" => () -> Greatest(F("driverid") * factor, 1; output_field = type),
        "Least"    => () -> Least(F("driverid") * factor, F("driverid") * factor; output_field = type),
        "Case"     => () -> Case([When("driverid__@gte" => 1, then = F("driverid") * factor)], default = 0,
                                 output_field = type))
    for (type, factor, last_fit) in (("integer", 100000000, 21), ("smallint", 1000, 32))
        for (fname, cast) in casts(type, factor)
            for (ctx, build) in (("alone", alone), ("cte", cte), ("subquery", sub))
                @testset "$(fname), $(type), $(ctx)" begin
                    @test overflow(() -> build(cast, "driverid__@gt" => last_fit)().list())
                    df = build(cast, "driverid__@lte" => last_fit)() |> DataFrame
                    @test nrow(df) == last_fit && all(r -> r.x == r.driverid * factor, eachrow(df))
                end
            end
            # In a filter, never read back: raises on the row all the same.
            @test overflow(() -> (q = M.Driver.objects; q.filter(cast() > 0); q.values("driverid"); q.list()))
        end
    end
    # bigint. In range, the largest integer reads back as itself on every engine.
    big(lookup, expr) = (q = M.Driver.objects; q.filter(lookup); q.values("x" => Cast(expr, "bigint")); q.list())
    @test only(big("driverid" => 1, F("driverid") * typemax(Int64)))[:x] == typemax(Int64)
    # Past 64 bits: a double MySQL's SIGNED would clamp to the largest integer, and PostgreSQL's ::bigint
    # refuses, raises on both (the guard on MySQL, the cast on PostgreSQL). SQLite refuses a fractional
    # operand cast to an integer (#1028), and saturates an integer product past 64 bits (it turns into a
    # REAL), which no guard can tell from a value: its measured departure.
    if by_engine(postgres = true, mysql = true, sqlite = false)
        @test overflow(() -> big("driverid" => 1, F("driverid") * 9.3e18))
    else
        @test only(big("driverid" => 2, F("driverid") * typemax(Int64)))[:x] == typemax(Int64)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Cast to a single-precision float: refused on SQLite, a Float32 on PostgreSQL (#1215)
# `real` means the value rounded to a 4-byte float. PostgreSQL computes it and its driver reads it back
# as a `Float32`; SQLite has no 4-byte float and kept the double (`Float64`), a different type and, for
# a value with no exact binary form, a different value. So SQLite refuses it, PostgreSQL builds it, and
# a double (`float8`, `FloatField()`) is a `Float64` on every engine.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1215: a cast to real is refused on SQLite and reads a Float32 on PostgreSQL" begin
    engine = engine_key()   # `departs[engine]` has no fallback: a backend added later states its row (#1179)
    departs = (sqlite = true, postgres = false, mysql = false)
    refusal(f) = try f(); nothing catch e; e end
    is_1215(e) = e isa PormG.QueryBuildError && occursin("#1215", sprint(showerror, e))
    proj(expr) = () -> (q = M.Result.objects; q.filter("raceid" => 2); q.values("resultid", "points", "x" => expr); q |> DataFrame)
    for expr in (Cast("points", "real"), Cast("grid", "float4"), Coalesce("points", 0; output_field = "real"))
        if departs[engine]
            @test is_1215(refusal(proj(expr)))
        else
            df = proj(expr)()
            @test nrow(df) > 0
            @test all(x -> x isa Float32, skipmissing(df.x))
        end
    end
    # The double is a `Float64` on every engine, and keeps the half points of race 2 exactly.
    df = proj(Cast("points", "float8"))()
    @test all(x -> x isa Float64, skipmissing(df.x))
    @test any(p -> !isinteger(p), df.points)
    @test isequal(df.x, df.points)
end

# ─────────────────────────────────────────────────────────────────────────────
# Cast an interval to a number: refused on SQLite, rejected by the PostgreSQL server (#1259)
# An interval has no numeric value: PostgreSQL rejects the cast when the query runs, which is the
# meaning (#1087's tie-breaker). SQLite stores a duration as its `HH:MM:SS.sss` text, and its cast read
# that text's hours, a silent different answer, so it refuses the cast when the query is built. The
# duration's text builds on every engine. Expected SQL, PostgreSQL: ("Tb"."fastestlaptime")::integer,
# which the server rejects with `cannot cast type interval to integer`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1259: an interval cast to a number is refused on SQLite and rejected by PostgreSQL" begin
    engine = engine_key()   # `departs[engine]` has no fallback: a backend added later states its row (#1179)
    departs = (sqlite = true, postgres = false, mysql = true)
    refusal(f) = try f(); nothing catch e; e end
    proj(expr) = () -> (q = M.Result.objects; q.filter("raceid" => 2); q.values("resultid", "x" => expr); q |> DataFrame)
    for expr in (Cast("fastestlaptime", PormG.Models.IntegerField()), Cast("fastestlaptime", "bigint"),
                 Cast("fastestlaptime", "numeric"), Cast("fastestlaptime", PormG.Models.FloatField()))
        e = refusal(proj(expr))
        if departs[engine]
            @test e isa PormG.QueryBuildError && occursin("#1259", sprint(showerror, e))
        else
            # Built, and the server's own error when it runs: the meaning, not a PormG refusal.
            @test e !== nothing && !(e isa PormG.QueryBuildError)
            @test occursin("cannot cast type interval to", sprint(showerror, e))
        end
    end
    df = proj(Cast("fastestlaptime", "text"))()
    @test nrow(df) > 0
    @test any(x -> x isa AbstractString, df.x)
end

# ─────────────────────────────────────────────────────────────────────────────
# Cast a date, a timestamp or a time to a number: refused on SQLite, rejected by PostgreSQL (#1260)
# The same meaning as #1259's interval: none of them has a numeric value, so PostgreSQL rejects the
# cast when the query runs. SQLite stores each as text and its cast read the leading digits (the
# year of `2009-03-29`, the hour of `06:00:00`), so it refuses the cast when the query is built. The
# part the message names is a number on every engine. Expected SQL, PostgreSQL: ("Tb"."date")::integer,
# which the server rejects with `cannot cast type date to integer`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1260: a date, a timestamp or a time cast to a number is refused on SQLite and rejected by PostgreSQL" begin
    engine = engine_key()   # `departs[engine]` has no fallback: a backend added later states its row (#1179)
    departs = (sqlite = true, postgres = false, mysql = true)
    refusal(f) = try f(); nothing catch e; e end
    proj(expr) = () -> (q = M.Race.objects; q.filter("raceid" => 2); q.values("raceid", "x" => expr); q |> DataFrame)
    for (expr, pg_type) in ((Cast("date", PormG.Models.IntegerField()), "date"), (Cast("date", "numeric(10,2)"), "date"),
                            (Cast("start_at", PormG.Models.IntegerField()), "timestamp"),
                            (Cast("start_at", PormG.Models.FloatField()), "timestamp"),
                            (Cast("time", PormG.Models.IntegerField()), "time"))
        e = refusal(proj(expr))
        if departs[engine]
            @test e isa PormG.QueryBuildError && occursin("#1260", sprint(showerror, e))
        else
            # Built, and the server's own error when it runs: the meaning, not a PormG refusal.
            @test e !== nothing && !(e isa PormG.QueryBuildError)
            @test occursin("cannot cast type $(pg_type)", sprint(showerror, e))
        end
    end
    # The spellings the message names: the year of race 2 (2009-04-05 in the F1 fixture).
    df = proj(Cast("date__@year", PormG.Models.IntegerField()))()
    @test df.x == [2009]
    df = proj(Cast(Extract("date", "year"), PormG.Models.IntegerField()))()
    @test df.x == [2009]
end

# ─────────────────────────────────────────────────────────────────────────────
# Cast a number to a date: refused on SQLite and MySQL, rejected by PostgreSQL (#1417)
# A number has no calendar date, so PostgreSQL rejects the cast when the query runs. SQLite's `date()`
# read the number as a Julian day (`date(5)` is `-4713-11-29`) and MySQL reads its digits as a date,
# silent different answers, so both refuse the cast when the query is built. The remedy the message
# names, days added to a date, builds on every engine. Expected SQL, PostgreSQL: ("Tb"."grid")::date,
# which the server rejects with `cannot cast type integer to date`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1417: a number cast to a date is refused on SQLite and MySQL and rejected by PostgreSQL" begin
    engine = engine_key()   # `departs[engine]` has no fallback: a backend added later states its row (#1179)
    departs = (sqlite = true, postgres = false, mysql = true)
    refusal(f) = try f(); nothing catch e; e end
    proj(expr) = () -> (q = M.Result.objects; q.filter("raceid" => 2); q.values("resultid", "x" => expr); q |> DataFrame)
    for (expr, pg_type) in ((Cast("grid", "date"), "integer"), (Cast("points", PormG.Models.DateField()), "double precision"))
        e = refusal(proj(expr))
        if departs[engine]
            @test e isa PormG.QueryBuildError && occursin("#1417", sprint(showerror, e))
        else
            # Built, and the server's own error when it runs: the meaning, not a PormG refusal.
            @test e !== nothing && !(e isa PormG.QueryBuildError)
            @test occursin("cannot cast type $(pg_type) to date", sprint(showerror, e))
        end
    end
    # The remedy: race 2 is 2009-04-05 in the F1 fixture, so a day later is the 6th.
    df = (q = M.Race.objects; q.filter("raceid" => 2); q.values("x" => F("date") + Day(1)); q |> DataFrame)
    @test startswith(string(only(df.x)), "2009-04-06")
end

# ─────────────────────────────────────────────────────────────────────────────
# A declared Case's literal default beside a typed branch (#1222)
# The `output_field` casts the CASE; the default used to bind as that type too, so PostgreSQL saw
# `THEN boolean ELSE $2::text` and rejected the query when it ran. It binds as the branches' type
# now: the boolean's text on each row, `'true'` from the branch and `'false'` from the default. An
# integer branch with a fractional default under `integer` runs too, the default (a `numeric`, as
# PostgreSQL types a written fraction) widening the CASE to `numeric` before the outer cast rounds it. SQLite refuses both shapes when the query is
# built (#1217's checks, #1028), which this does not change. A text default beside an integer branch
# is text beside a number, which the `output_field` does not settle: refused on every engine when the
# query is built (#1327; PostgreSQL used to reject it at the server). The explicit spelling,
# `Cast(F("result"), "text")` in the branch, reads the branch's text on every engine.
# Expected SQL, PostgreSQL: (CASE WHEN "Tb"."result" = $1 THEN "Tb"."boolean_field" ELSE $2::boolean END)::text
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1222: a declared Case's literal default binds as its branches' type" begin
    engine = engine_key()   # `departs[engine]` has no fallback: a backend added later states its row (#1179)
    # #1217/#1028: SQLite refuses the boolean and the float default; MySQL only the boolean (#1028).
    departs = (sqlite = (bool_text = true, int_float = true), postgres = (bool_text = false, int_float = false),
               mysql = (bool_text = true, int_float = false))
    marker = "case1222"
    purge() = (p = M.New_join_position.objects; p.filter("description" => marker); p.exists() && p.delete())
    refusal(f) = try f(); nothing catch e; e end
    rows(expr) = () -> (q = M.New_join_position.objects; q.filter("description" => marker);
                        q.values("result", "x" => expr); q.order_by("result"); q |> DataFrame)
    try
        purge()
        M.New_join_position.objects.create("description" => marker, "boolean_field" => true, "result" => 1)
        M.New_join_position.objects.create("description" => marker, "boolean_field" => false, "result" => 2)
        bool_text = Case(When("result" => 1, then = F("boolean_field")), default = false, output_field = "text")
        int_float = Case(When("result" => 1, then = F("result")), default = 1.5, output_field = "integer")
        int_text = Case(When("result" => 1, then = F("result")), default = "none", output_field = "text")
        for (name, expr, want) in ((:bool_text, bool_text, ["true", "false"]), (:int_float, int_float, [1, 2]))
            if departs[engine][name]
                @test refusal(rows(expr)) isa PormG.QueryBuildError
            else
                @test rows(expr)().x == want
            end
        end
        # #1327: text beside a number, refused on every engine whatever the `output_field`; the cast in
        # the branch is the spelling that states it.
        e = refusal(rows(int_text))
        @test e isa PormG.QueryBuildError && occursin("(#1327)", sprint(showerror, e))
        cast_text = Case(When("result" => 1, then = Cast(F("result"), "text")), default = "none", output_field = "text")
        @test rows(cast_text)().x == ["1", "none"]
    finally
        purge()
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# `Sum` over a `bigint` is an integer on every engine (#1147)
# PostgreSQL widens `sum(bigint)` to `numeric`, which read as a `Decimal` and kept the half once divided
# (`Sum("resultid") / 2` over results 1 and 2 was 1.5 there and 1 on SQLite). PormG renders
# `SUM(x)::bigint` there, so a sum of an IDField, a conditional count and integer arithmetic read an
# `Int64` and divide as integers, checked against Julia's own sums over the same rows.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1147: Sum over a bigint reads an Int64 and divides as an integer on every engine" begin
    # Results 1 and 2: their ids sum to 3, an odd total, so a kept half would show.
    q = M.Result.objects
    q.filter("resultid__@in" => [1, 2])
    q.values("ids" => Sum("resultid"), "half" => Sum("resultid") / 2,
             "half_int" => Cast(Sum("resultid") / 2, PormG.Models.IntegerField()))
    df = q |> DataFrame
    @test nrow(df) == 1
    @test df[1, :ids] isa Int64 && df[1, :ids] == 3
    @test df[1, :half] isa Integer && df[1, :half] == 1
    @test df[1, :half_int] == 1

    q = M.Result.objects
    q.filter("raceid" => 18)
    q.values("resultid", "grid", "positionorder")
    rows = q |> DataFrame
    @test nrow(rows) > 3
    q = M.Result.objects
    q.filter("raceid" => 18)
    q.values("raceid",
             "podiums" => Sum(Case(When("positionorder__@lte" => 3, then = 1), default = 0)),
             "shifted" => Sum(F("grid") + 1))
    df = q |> DataFrame
    @test nrow(df) == 1
    @test df[1, :podiums] isa Int64 && df[1, :podiums] == count(<=(3), rows.positionorder)
    @test df[1, :shifted] isa Int64 && df[1, :shifted] == sum(rows.grid .+ 1)

end

# ─────────────────────────────────────────────────────────────────────────────
# A decimal or mixed quotient is the same fraction on every engine (#1150)
# SQLite stores a whole `DecimalField` value (`9.00`) as an INTEGER, and a value that is one of several
# — a `Lag` over an integer with a fractional `default`, `Coalesce("grid", 0.5)` — is the row's own
# integer where an integer supplied it, so `x / 2` was `4` there where PostgreSQL computes `4.5`. SQLite
# now divides such a quotient as REAL (`CAST(x AS REAL) / ?`), so both engines read the fraction,
# checked against Julia's own division over the same rows: projected, filtered on, and cast to text.
# `NullIf(<integer>, <fraction>)` has the integer's type on both (PostgreSQL casts its promotion back),
# so it divides as an integer. A fraction cast to an integer is still the #1028 meaning SQLite truncates.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1150: a decimal or mixed quotient reads the same fraction on every engine" begin
    # Constructor results with points: a DecimalField whose whole values SQLite stores as INTEGER.
    q = M.Constructor_results.objects
    q.filter("points__@gt" => 0)
    q.values("constructorresultsid", "points", "half" => F("points") / 2, "t" => Cast(F("points") / 2, "text"))
    q.order_by("constructorresultsid")
    df = q |> DataFrame
    @test nrow(df) > 0
    @test any(p -> isinteger(p) && isodd(Int(p)), df.points)   # a half to keep is exercised
    @test isempty([r.constructorresultsid for r in eachrow(df) if Float64(r.half) != Float64(r.points) / 2])
    @test isempty([r.constructorresultsid for r in eachrow(df) if parse(Float64, r.t) != Float64(r.points) / 2])
    # The row set a filter on the quotient selects: `points / 2 > 4` keeps a `9` (`4.5`) on every engine.
    q = M.Constructor_results.objects
    q.filter(F("points") / 2 > 4)
    q.values("constructorresultsid", "points")
    filtered = q |> DataFrame
    q = M.Constructor_results.objects
    q.filter("points__@gt" => 8)
    q.values("constructorresultsid", "points")
    expected = q |> DataFrame
    @test any(p -> Float64(p) == 9.0, expected.points)
    @test sort(filtered.constructorresultsid) == sort(expected.constructorresultsid)

    # A `Lag` over an integer with a fractional `default` is a float (`lag(int4, int, float8)`): its
    # quotient keeps the fraction on both engines.
    q = M.Result.objects
    q.filter("raceid" => 18)
    q.values("resultid", "grid", "x" => Lag("grid"; default = 1.5, over = WindowOver(order_by = "resultid")) / 2,
             "c" => Coalesce("grid", 0.5) / 2, "n" => NullIf("grid", 0.5) / 2)
    q.order_by("resultid")
    df = q |> DataFrame
    @test any(isodd, df.grid)                  # a half to keep is exercised
    @test Float64.(df.x) == [i == 1 ? 1.5 / 2 : df.grid[i - 1] / 2 for i in 1:nrow(df)]
    @test Float64.(df.c) == df.grid ./ 2
    # `NullIf(grid, 0.5)` is the integer grid: an integer quotient on both engines.
    @test Int.(df.n) == div.(df.grid, 2)

    # Cast to an integer, the fraction means the nearest integer, which SQLite's cast truncates (#1028).
    to_int = () -> (q = M.Result.objects; q.filter("raceid" => 18);
                    q.values("resultid", "grid", "x" => Cast(Coalesce("grid", 0.5) / 2, PormG.Models.IntegerField()));
                    q.order_by("resultid"); q |> DataFrame)
    if by_engine(sqlite = true, postgres = false, mysql = false)   # this engine departs from the meaning: it refuses
        err = try to_int(); nothing catch e; e end
        @test err isa PormG.QueryBuildError && occursin("so PormG refuses it on SQLite (#1028)", sprint(showerror, err))
    else
        df = to_int()
        # `Coalesce(<integer>, 0.5)` is a `float8` there, whose cast rounds a tie to even (`2.5` → `2`), and so
        # is MySQL's `DOUBLE` cast: the literals bind as doubles there.
        @test Int.(df.x) == round.(Int, df.grid ./ 2, RoundNearest)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# A float literal that fits the scale, on both engines (#1050)
# `1.5`, `0.1` and `2.25` have at most two places, so `numeric(10,2)` has nothing to round: both
# engines read the literal's own value (a `Decimal` on PostgreSQL, a `Float64` on SQLite). One with
# more places is still refused.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1050: a float literal within the scale reads the same value on both engines" begin
    q = M.Driver.objects
    q.filter("driverid" => 1)
    q.values("a" => Cast(Value(1.5), "numeric(10,2)"),
             "b" => Cast(Value(0.1), "numeric(10,2)"),
             "c" => Coalesce(Value(2.25), Value(0.0); output_field = "numeric(10,2)"))
    df = q |> DataFrame
    @test (Float64(df[1, :a]), Float64(df[1, :b]), Float64(df[1, :c])) == (1.5, 0.1, 2.25)
    err = try
        q = M.Driver.objects; q.filter("driverid" => 1); q.values("x" => Cast(Value(2.675), "numeric(10,2)")); q |> DataFrame
        nothing
    catch e
        e
    end
    # One with more places means the value rounded to the scale (#1147): SQLite, which keeps every
    # digit, refuses it, and PostgreSQL builds it.
    if by_engine(sqlite = true, postgres = false, mysql = false)   # this engine departs from the meaning: it refuses
        @test err isa PormG.QueryBuildError && occursin("a Float64 literal with 3 decimal places", sprint(showerror, err))
    else
        @test err === nothing
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Round(x, d) renders each engine's own ROUND, as Django's does (#1061)
# Measured on PostgreSQL 16.15 and SQLite 3.45.1: `Round(2.675, 2)` is 2.68 on one and 2.67 on the
# other (SQLite rounds the stored double), so a decimal tie can differ in its last digit, and by no
# more. Text changes the value itself and is refused on every engine (#1061). A negative d rounds to
# tens: PostgreSQL computes it, `ROUND((x)::numeric, -1)::integer` over an integer column, and SQLite's
# `ROUND` has none, so there it is a `BackendCapabilityError` (#1044, #1167).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1061: Round(x, d) renders each engine's ROUND; text is refused, a negative d where ROUND has none" begin
    refusal(f) = try f(); nothing catch e; e end
    is_1061(e) = e isa PormG.QueryBuildError && occursin("#1061", sprint(showerror, e))
    proj(m, expr) = () -> (q = m.objects; q.filter("raceid" => 2); q.values("x" => expr); q |> DataFrame)
    @test is_1061(refusal(() -> (q = M.Driver.objects; q.filter("driverid" => 1); q.values("x" => Round("driverref", 2)); q |> DataFrame)))
    # #1293: text under any number function, `Round(x)` included, is refused before the query runs;
    # SQLite read `'hamilton'` as 0. A cast that says it holds numbers builds and reads them.
    for expr in (Round("driverref"), Floor("driverref"), Sum("driverref"))
        err = refusal(() -> (q = M.Driver.objects; q.filter("driverid" => 1); q.values("x" => expr); q |> DataFrame))
        @test err isa PormG.QueryBuildError && occursin("(#1293)", sprint(showerror, err))
    end
    df = (q = M.Result.objects; q.filter("resultid" => 1); q.values("x" => Floor(Cast("positiontext", PormG.Models.FloatField()))); q |> DataFrame)
    @test only(df.x) == 1
    tens() = (q = M.Driver.objects; q.filter("number__@isnull" => false); q.values("number", "x" => Round("number", -1)); q |> DataFrame)
    if by_engine(sqlite = true, postgres = false, mysql = false)   # SQLite's ROUND has no negative precision
        err = refusal(tens)
        @test err isa PormG.BackendCapabilityError && occursin("which SQLite does not support", sprint(showerror, err))
    else
        df = tens()
        @test nrow(df) > 0
        @test all(r -> r.x isa Integer && r.x == round(r.number, RoundNearestTiesAway; digits = -1), eachrow(df))
    end

    # A float to places, over race 2 (the 2009 Malaysian GP, half points): within one unit of the
    # last place of Julia's half-away rounding, whichever engine served the row.
    q = M.Result.objects
    q.filter("raceid" => 2)
    q.values("points", "r1" => Round("points", 1), "r2" => Round("points", 2))
    df = q |> DataFrame
    @test nrow(df) > 0
    @test all(r -> abs(Float64(r.r1) - round(Float64(r.points), RoundNearestTiesAway; digits = 1)) <= 0.1 + 1e-9, eachrow(df))
    @test all(r -> abs(Float64(r.r2) - round(Float64(r.points), RoundNearestTiesAway; digits = 2)) <= 0.01 + 1e-9, eachrow(df))
    df = proj(M.Result, Round(Avg("points"), 1))()
    @test nrow(df) == 1 && !ismissing(df[1, :x])

    # A two-place DecimalField at two places reads its own value; to one place it renders too.
    q = M.Constructor_standings.objects
    q.filter("raceid" => 2)
    q.values("points", "wins", "r" => Round("points", 2), "r1" => Round("points", 1), "w" => Round("wins", 1),
             "c" => Cast(Round("points", 2), "numeric(10,2)"))   # the docs' example: at most 2 places
    df = q |> DataFrame
    @test nrow(df) > 0
    @test all(r -> Float64(r.r) == Float64(r.points), eachrow(df))
    @test all(r -> Float64(r.c) == Float64(r.points), eachrow(df))
    @test all(r -> Float64(r.w) == Float64(r.wins), eachrow(df))
    @test all(r -> abs(Float64(r.r1) - Float64(r.points)) <= 0.05 + 1e-9, eachrow(df))
    df = proj(M.Result, Round(Value(1.5), 2))()
    @test Float64(df[1, :x]) == 1.5
end

# ─────────────────────────────────────────────────────────────────────────────
# #1070: a date part is checked by what it reads, and reads the same on both engines.
# `Extract` and the `__@` transform it is sugar for are one node: they return the same values, and
# those values are the column's own (the hour of the UTC instant, the minute of the `TimeField`, the
# month of the date) — computed in Julia from the rows read back, not from another transform. A part
# over a column it cannot read is refused when the query is built, on both engines: before #1070
# `Extract(date, "HOUR")` answered 0 on SQLite and failed on PostgreSQL. A filter value outside the
# part's range raises rather than matching nothing.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1070: a date part reads its column the same on both engines, or is refused" begin
    to_utc(z) = z isa TimeZones.ZonedDateTime ? DateTime(TimeZones.astimezone(z, TimeZones.tz"UTC")) : DateTime(z)
    q = M.Race.objects
    q.filter("start_at__@isnull" => false, "time__@isnull" => false)
    q.values("raceid", "start_at", "time", "date",
             "h_extract" => Extract("start_at", "HOUR"), "h_transform" => "start_at__@hour",
             "clock" => Extract("time", "MINUTE"), "m" => Extract("date", "MONTH"), "doy" => Extract("date", "DOY"))
    q.order_by("raceid")
    rows = q.list(:dict)
    @test length(rows) > 100
    for r in rows
        @test r[:h_extract] == r[:h_transform] == hour(to_utc(r[:start_at]))
        # A `TimeField` reads back as its text on SQLite and a `Time` on PostgreSQL.
        @test r[:clock] == minute(r[:time] isa Dates.Time ? r[:time] : Dates.Time(String(r[:time])))
        @test r[:m] == month(r[:date])
        @test r[:doy] == dayofyear(r[:date])
    end

    # Refused at build time, so the SQL never reaches either engine.
    @test_throws PormG.QueryBuildError M.Race.objects.values("h" => Extract("date", "HOUR")).list(:dict)
    @test_throws PormG.QueryBuildError M.Race.objects.values("y" => Extract("time", "YEAR")).list(:dict)
    @test_throws PormG.InvalidValueError M.Race.objects.filter("date__@month" => 13).list(:dict)
    # A month in range still filters: the count is the one the dates themselves give.
    months = [month(r[:date]) for r in M.Race.objects.values("date").list(:dict)]
    @test length(M.Race.objects.filter("date__@month" => 12).values("raceid").list(:dict)) == count(==(12), months)
end

# ─────────────────────────────────────────────────────────────────────────────
# #1388: a calendar part over a duration EXPRESSION is refused when the query is built, on every
# engine, as #1070 refuses it over a `DurationField` column. Before, SQLite read `Extract(F("fastestlaptime")
# * 2, "year")` as 2000 and PostgreSQL as 0, and `ToChar(…, "YYYY-MM")` as "2000-01" and "0000-00".
# A clock part of the same expression is refused too, on every engine: SQLite read NULL for a
# duration over a day, and PostgreSQL's component depends on how the interval was formed (both
# measured on #1388). The remedy the upgrade entry names — the date plus the duration, a timestamp —
# reads the race's year back, since no fastest lap is a day long.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1388: a calendar or clock part over a duration expression is refused; a timestamp's builds" begin
    for (q, expr) in ((M.Result.objects, Extract(F("fastestlaptime") * 2, "year")),
                      (M.Result.objects, Extract(Sum("fastestlaptime"), "month")),
                      (M.Result.objects, ToChar(F("fastestlaptime") * 2, "YYYY-MM")),
                      (M.Race.objects, Extract(F("start_at") - F("date"), "quarter")))
        e = try; q.values("v" => expr).list(); nothing; catch err; err; end
        @test e isa PormG.QueryBuildError && occursin("(#1388)", sprint(showerror, e))
    end
    # The clock part: refused on every engine, with the same reason.
    for (q, expr) in ((M.Result.objects, Extract(F("fastestlaptime") * 2, "minute")),
                      (M.Result.objects, Extract(Sum("fastestlaptime"), "hour")),
                      (M.Race.objects, Extract(F("start_at") - F("fp1_date"), "hour")))
        e = try; q.values("v" => expr).list(); nothing; catch err; err; end
        @test e isa PormG.QueryBuildError && occursin("a duration has none", sprint(showerror, e)) &&
              occursin("(#1388)", sprint(showerror, e))
    end
    rows = M.Result.objects.filter("fastestlaptime__@isnull" => false, "resultid__@lte" => 200).
        values("raceid__date", "y" => Extract(F("raceid__date") + F("fastestlaptime"), "year")).list()
    @test !isempty(rows)
    @test all(r -> r[:y] == year(r[:raceid__date]), rows)
end

# ─────────────────────────────────────────────────────────────────────────────
# #1068: a date part over a foreign key reads the key the column holds, on both engines.
# `M.Result.raceid` holds the race's integer id, so `raceid__@year` is refused when the query is built
# — before #1068 it reached PostgreSQL as `EXTRACT(YEAR FROM <integer>)` and SQLite read the integer
# as text. Through the relation, the race's date is a date, and its year is the race's `year` column.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1068: a date part over an integer-keyed foreign key is refused on both engines" begin
    @test_throws PormG.QueryBuildError M.Result.objects.values("y" => "raceid__@year").list(:dict)
    @test_throws PormG.QueryBuildError M.Result.objects.values("y" => Extract("raceid", "YEAR")).list(:dict)
    rq = M.Result.objects
    rq.filter("resultid__@lte" => 200)
    rq.values("resultid", "a" => "raceid__date__@year", "b" => "raceid__year")
    rows = rq.list(:dict)
    @test length(rows) > 100
    @test all(r -> r[:a] == r[:b], rows)
end

# ─────────────────────────────────────────────────────────────────────────────
# #1086: a pattern lookup takes a fragment of the column's text, on both engines.
# `"2009"` is a prefix of every 2009 date and of every 2009 `"YYYY-MM"` label, so all three spellings
# select the races `"date__@year" => 2009` selects. Before #1086 the two `YYYY-MM` spellings refused
# the fragment as "not YYYY-MM", and the date column was a bare `LIKE` on a `date`, which PostgreSQL
# has no operator for. The independent answer is the `@year` filter, which reads no text at all.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1086: a pattern lookup matches a fragment of the date's text" begin
    ids(q) = sort([r[:raceid] for r in q.list(:dict)])
    want = ids(M.Race.objects.filter("date__@year" => 2009).values("raceid"))
    @test !isempty(want)
    alias = M.Race.objects
    alias.values("raceid", "ym" => ToChar("date", "YYYY-MM"))
    alias.filter("ym__@startswith" => "2009")
    @test ids(alias) == want
    @test ids(M.Race.objects.filter("date__@yyyy_mm__@startswith" => "2009").values("raceid")) == want
    @test ids(M.Race.objects.filter("date__@startswith" => "2009").values("raceid")) == want
    # A transform reads the text of what it yields: `@date` a date, `@year` an integer's digits.
    @test ids(M.Race.objects.filter("date__@date__@startswith" => "2009").values("raceid")) == want
    decade = ids(M.Race.objects.filter("date__@year__@range" => [2000, 2009]).values("raceid"))
    @test !isempty(decade)
    @test ids(M.Race.objects.filter("date__@year__@startswith" => "200").values("raceid")) == decade
end

# ─────────────────────────────────────────────────────────────────────────────
# #1088 / #1083: a comparison over a date part binds its bound, and both engines answer it the same.
# The range is checked for `=` only, so `@lt 13` and `F(...) > 12` build. The answer is the natural one:
# every race has a month below 13 and none has one above 12, whichever spelling asks.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1088/#1083: an out-of-range bound on a date part selects every row or none" begin
    total = length(M.Race.objects.values("raceid").list(:dict))
    @test total > 100
    @test length(M.Race.objects.filter("date__@month__@lt" => 13).values("raceid").list(:dict)) == total
    @test isempty(M.Race.objects.filter(F("date__@month") > 12).values("raceid").list(:dict))
    @test length(M.Race.objects.filter(Extract("date", "MONTH") >= 1).values("raceid").list(:dict)) == total
    @test_throws PormG.InvalidValueError M.Race.objects.filter(F("date__@month") == 13).list(:dict)
end

# ─────────────────────────────────────────────────────────────────────────────
# #1091: a `DateField` year comparison outside 1–9999 compares the extracted year, on both engines.
# The range rewrite cannot build a `Date` for year 99999, and a comparison's year is a bound (#1088), so
# the filter falls back to `EXTRACT(YEAR …)`: `>= 99999` selects no race and `< 99999` every race.
# An exact year outside the range, and `@in`, still raise when the query is built.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1091: an out-of-range @year comparison on a DateField falls back to the extracted year" begin
    total = length(M.Race.objects.values("raceid").list(:dict))
    @test isempty(M.Race.objects.filter("date__@year__@gte" => 99999).values("raceid").list(:dict))
    @test length(M.Race.objects.filter("date__@year__@lt" => 99999).values("raceid").list(:dict)) == total
    @test_throws PormG.InvalidValueError M.Race.objects.filter("date__@year" => 99999).list(:dict)
    @test_throws PormG.InvalidValueError M.Race.objects.filter("date__@year__@in" => [99999]).list(:dict)
end

# ─────────────────────────────────────────────────────────────────────────────
# #1147: Floor/Ceil/Abs over an integer keep it on both engines, so an integer quotient is one.
# PostgreSQL rendered `FLOOR(("Tb"."grid")::numeric)`, a `numeric`, so `Floor("grid") / 2` kept the half
# (`3.5`) where SQLite divides integers (`3`). It now renders `FLOOR(("Tb"."grid")::numeric)::integer`
# and `ABS("Tb"."grid")`. Expected: every value equals the Julia integer computed from the row's own
# column, read back as an `Integer` on both engines. `Abs(Value(-5))` binds `$1::bigint`: the case the
# `::numeric` cast was once for (an untyped parameter, which `abs` cannot resolve) stays covered.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1147: Floor/Ceil/Abs over an integer read an integer and divide as one" begin
    rows = M.Result.objects.filter("grid__@gt" => 0).
        values("resultid", "grid", "f" => Floor("grid"), "c" => Ceil("grid"), "a" => Abs("grid"),
               "fid" => Floor("resultid"), "half" => Floor("grid") / 2, "ahalf" => Abs("grid") / 2,
               "lit" => Abs(Value(-5))).
        order_by("resultid").limit(20).list(:dict)
    @test length(rows) == 20
    @test any(r -> isodd(r[:grid]), rows)   # an odd grid is where the half would show
    for r in rows
        @test r[:f] isa Integer && r[:f] == r[:grid]
        @test r[:c] isa Integer && r[:c] == r[:grid]
        @test r[:a] isa Integer && r[:a] == r[:grid]
        @test r[:fid] isa Integer && r[:fid] == r[:resultid]
        @test r[:half] isa Integer && r[:half] == div(r[:grid], 2)
        @test r[:ahalf] isa Integer && r[:ahalf] == div(r[:grid], 2)
        @test r[:lit] == 5
    end
    # An integer date part is one too (#1135's refusal of it, divided, is gone).
    races = M.Race.objects.values("raceid", "year", "y" => Floor("date__@year") / 2).
        order_by("raceid").limit(10).list(:dict)
    @test length(races) == 10
    @test all(r -> r[:y] isa Integer && r[:y] == div(r[:year], 2), races)
    # #1157: `Length` and a ranking window are integers to the type walk, so a `Floor` over them divides
    # as an integer on both engines too (checked against Julia over the same rows).
    drivers = M.Driver.objects.values("driverid", "surname", "h" => Floor(Length("surname")) / 2,
                                      "r" => Floor(Rank(over = WindowOver(order_by = "driverid"))) / 2).
        order_by("driverid").limit(20).list(:dict)
    @test length(drivers) == 20
    @test any(d -> isodd(length(d[:surname])), drivers)   # a half to drop is exercised
    @test all(d -> d[:h] isa Integer && d[:h] == div(length(d[:surname]), 2), drivers)
    @test all(((i, d),) -> d[:r] isa Integer && d[:r] == div(i, 2), enumerate(drivers))
end

# ─────────────────────────────────────────────────────────────────────────────
# #1147: Floor over a CTE column — an Avg, a ranking window, an integer Case — and over a Case directly
# gives one answer on both engines, divided, cast and summed too. Found reviewing #1156, the duplicate
# of this step. A CTE column was typed by its READ kind only, which a `Rank` or an integer `Case` does
# not have, so PostgreSQL rendered `FLOOR(("R1_1"."rk")::numeric)` and `/ 2` kept the half SQLite
# drops (`2.5` against `2`). It now renders `FLOOR(("R1_1"."rk")::numeric)::bigint`. An `Avg` column
# is no integer, so its floor stays `FLOOR((…)::numeric)` and must floor `7.5` to `7` — not keep it
# as an integer cast would round it. Expected: every value equals what Julia computes from the row's
# own CTE column, so both engines give the same numbers (the read type of a `Sum` or an `Avg` floor
# is each engine's own: a `Decimal` on PostgreSQL).
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1147: Floor over a CTE Avg, ranking or Case column, and over a Case, agree on both engines" begin
    # An `Avg` of grids 7 and 8 in each race is 7.5.
    avg_body() = M.Result.objects.filter("grid__@in" => [7, 8]).values("raceid", "a" => Avg("grid"))
    function over_avg(exprs...)
        q = M.Race.objects
        q.with("g" => avg_body(), join_field = "raceid" => "raceid", join_type = "INNER")
        q.filter("raceid__@lte" => 50)
        q.values("raceid", "raw" => CTE("g", "a"), exprs...)
        return q.order_by("raceid").list(:dict)
    end
    a = CTE("g", "a")
    rows = over_avg("f" => Floor(a), "h" => Floor(a) / 2, "c" => Cast(Floor(a), Models.IntegerField()))
    @test !isempty(rows)
    @test any(r -> Float64(r[:raw]) == 7.5, rows)
    for r in rows
        raw = Float64(r[:raw])
        @test Float64(r[:f]) == floor(raw)
        raw == 7.5 && @test Float64(r[:f]) == 7.0
        @test Float64(r[:h]) == floor(raw) / 2          # no integer, so the half stays on both engines
        @test r[:c] isa Integer && r[:c] == Int(floor(raw))
    end
    total = only(M.Race.objects.with("g" => avg_body(), join_field = "raceid" => "raceid", join_type = "INNER").
        filter("raceid__@lte" => 50).values("x" => Sum(Floor(a))).list(:dict))[:x]
    @test Float64(total) == sum(r -> floor(Float64(r[:raw])), rows)
    # A fraction cast to an integer means the nearest one (#1147): PostgreSQL rounds `3.5` to `4`, and
    # SQLite, whose cast truncates it to `3`, refuses it.
    if by_engine(sqlite = true, postgres = false, mysql = false)   # this engine departs from the meaning: it refuses
        @test_throws PormG.QueryBuildError over_avg("x" => Cast(Floor(a) / 2, Models.IntegerField()))
    else
        for r in over_avg("x" => Cast(Floor(a) / 2, Models.IntegerField()))
            @test r[:x] == round(Int, floor(Float64(r[:raw])) / 2, RoundNearestTiesAway)
        end
    end

    # An integer CTE column: a ranking window, or a `Case` of integers. Its floor is the column, so
    # divided it is integer division on both engines.
    function check_integer_column(label, make_body)
        col = CTE("c", "v")
        q = M.Result.objects
        q.with("c" => make_body(), join_field = "resultid" => "resultid", join_type = "INNER")
        rows = q.values("resultid", "raw" => col, "f" => Floor(col), "h" => Floor(col) / 2,
                        "c" => Cast(Floor(col), Models.IntegerField()),
                        "ch" => Cast(Floor(col) / 2, Models.IntegerField())).
            order_by("resultid").list(:dict)
        @testset "$label" begin
            @test length(rows) > 1
            @test any(r -> isodd(r[:raw]), rows)   # an odd value is where the half would show
            for r in rows
                @test r[:f] isa Integer && r[:f] == r[:raw]
                @test r[:h] isa Integer && r[:h] == div(r[:raw], 2)
                @test r[:c] == r[:raw]
                @test r[:ch] == div(r[:raw], 2)
            end
            s = M.Result.objects
            s.with("c" => make_body(), join_field = "resultid" => "resultid", join_type = "INNER")
            @test Float64(only(s.values("x" => Sum(Floor(col))).list(:dict))[:x]) == sum(r -> r[:raw], rows)
        end
    end
    over() = WindowOver(order_by = ["grid", "resultid"])
    case() = Case(When("grid__@gt" => 10, then = 7), default = 3)
    body_of = Dict(
        "Rank"      => () -> M.Result.objects.filter("raceid" => 18).values("resultid", "v" => Rank(over = over())),
        "DenseRank" => () -> M.Result.objects.filter("raceid" => 18).values("resultid", "v" => DenseRank(over = over())),
        "RowNumber" => () -> M.Result.objects.filter("raceid" => 18).values("resultid", "v" => RowNumber(over = over())),
        "Case"      => () -> M.Result.objects.filter("raceid" => 18).values("resultid", "v" => case()),
    )
    for label in ("Rank", "DenseRank", "RowNumber", "Case")
        check_integer_column(label, body_of[label])
    end

    # The same `Case`, not through a CTE.
    rows = M.Result.objects.filter("raceid" => 18).
        values("resultid", "grid", "f" => Floor(case()), "h" => Floor(case()) / 2,
               "c" => Cast(Floor(case()), Models.IntegerField()), "ch" => Cast(Floor(case()) / 2, Models.IntegerField())).
        order_by("resultid").list(:dict)
    @test length(rows) > 1
    for r in rows
        e = r[:grid] > 10 ? 7 : 3
        @test r[:f] isa Integer && r[:f] == e
        @test r[:h] isa Integer && r[:h] == div(e, 2)
        @test r[:c] == e && r[:ch] == div(e, 2)
    end
    total = only(M.Result.objects.filter("raceid" => 18).values("x" => Sum(Floor(case()))).list(:dict))[:x]
    @test Float64(total) == sum(r -> r[:grid] > 10 ? 7 : 3, rows)
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite's ISO-week parts and its date cast give PostgreSQL's values, across year boundaries
# `@week` / `@iso_year` / `@iso_week_day` (`Extract(x, "WEEK" | "ISOYEAR" | "ISODOW")`) render
# `EXTRACT(WEEK FROM x)::integer` on PostgreSQL, and on SQLite arithmetic over the Thursday of x's
# Monday-started week, `date(x, '-3 days', 'weekday 4')` (#636). `Cast(x, "date")` renders `x::date`
# on PostgreSQL and `date(x)` on SQLite (#822).
# Why: dates are a core type, and both SQLite spellings render the same value with SQLite's own date
# functions (Django's SQLite backend casts to a date with `date()` too). That is rendering, not an
# emulated feature, so neither raises `BackendCapabilityError`, on the condition that the values
# are the same. The year boundary is where an ISO week leaves the calendar: Dec 29 – Jan 3 can
# belong to either year, and a year can have a week 53. So every day from Dec 25 to Jan 7 of
# 2014/15 … 2027/28 is checked. That covers every weekday Jan 1 falls on, and the 53-week years 2015,
# 2020 and 2026. The expected values come from Julia's calendar (`Dates.week`, the year of the
# week's Thursday, `Dates.dayofweek`), plus literal pins, so db_2 and db_sl must give the same
# numbers. Timestamps are read in UTC, the session time zone PormG opens both drivers with.
# ─────────────────────────────────────────────────────────────────────────────
@testset "ISO-week parts and the date cast: the same values on both engines, across year boundaries" begin
    iso(d::Date) = (week(d), year(d + Day(4 - dayofweek(d))), dayofweek(d))
    parts(x) = ("w" => Extract(x, "WEEK"), "y" => Extract(x, "ISOYEAR"), "d" => Extract(x, "ISODOW"))
    got(r) = (Int(r[:w]), Int(r[:y]), Int(r[:d]))
    asdate(v) = Date(string(v)[1:10])
    utc_date(z) = Date(DateTime(TimeZones.astimezone(z, TimeZones.tz"UTC")))
    function one_row(pairs...)
        q = M.Race.objects
        q.filter("raceid" => 1)
        q.values(pairs...)
        return only(q.list())
    end
    edge(d::Date) = (month(d) == 12 && day(d) >= 29) || (month(d) == 1 && day(d) <= 3)

    @testset "a date column: every driver's birth date" begin
        q = M.Driver.objects
        q.values("dob", "w" => "dob__@week", "y" => "dob__@iso_year", "d" => "dob__@iso_week_day",
                 "c" => Cast("dob", "date"))
        rows = q.list()
        @test length(rows) > 800
        @test all(r -> got(r) == iso(asdate(r[:dob])), rows)
        @test all(r -> asdate(r[:c]) == asdate(r[:dob]), rows)
        # Not vacuous: some drivers were born in the Dec 29 – Jan 3 window.
        @test count(r -> edge(asdate(r[:dob])), rows) >= 10
    end

    @testset "date literals from Dec 25 to Jan 7, 2014/15 … 2027/28" begin
        for y in 2014:2027, d in Date(y, 12, 25):Day(1):Date(y + 1, 1, 7)
            r = one_row("c" => Cast(Value(d), "date"), parts(Cast(Value(d), "date"))...)
            @test asdate(r[:c]) == d
            @test got(r) == iso(d)
        end
    end

    @testset "literal pins at the boundary" begin
        for (d, want) in (Date(2014, 12, 29) => (1, 2015, 1),    # a Monday: week 1 of the next year
                          Date(2016, 1, 3)   => (53, 2015, 7),   # a Sunday: week 53 of the year before
                          Date(2019, 12, 30) => (1, 2020, 1),
                          Date(2021, 1, 1)   => (53, 2020, 5),
                          Date(2022, 1, 2)   => (52, 2021, 7),   # 2021 has no week 53
                          Date(2027, 1, 1)   => (53, 2026, 5))
            @test got(one_row(parts(Cast(Value(d), "date"))...)) == want
        end
    end

    # The UTC+2 literal is 2020-12-31 22:30 UTC, so its date is the instant's, not the 2021-01-01 the
    # offset was written in. PostgreSQL read the wall-clock date until #1175 typed it `timestamptz`.
    @testset "timestamps near midnight, cast to a date" begin
        for (v, want) in (DateTime(2020, 12, 31, 23, 30) => Date(2020, 12, 31),
                          DateTime(2021, 1, 3, 23, 59, 59) => Date(2021, 1, 3),   # Sunday of 2020's week 53
                          DateTime(2021, 1, 4, 0, 0, 1) => Date(2021, 1, 4),     # Monday of 2021's week 1
                          TimeZones.ZonedDateTime(DateTime(2020, 12, 31, 23, 30), TimeZones.tz"UTC") => Date(2020, 12, 31),
                          TimeZones.ZonedDateTime(DateTime(2021, 1, 1, 0, 30),
                                                  TimeZones.FixedTimeZone("UTC+2", 7200)) => Date(2020, 12, 31))
            r = one_row("c" => Cast(Value(v), "date"), parts(Cast(Value(v), "date"))...)
            @test asdate(r[:c]) == want
            @test got(r) == iso(want)
        end
    end

    @testset "a timestamp column: every race's start" begin
        q = M.Race.objects
        q.filter("start_at__@isnull" => false)
        q.values("start_at", "c" => Cast("start_at", "date"),
                 "w" => "start_at__@week", "y" => "start_at__@iso_year", "d" => "start_at__@iso_week_day")
        rows = q.list()
        @test length(rows) > 300
        @test all(r -> asdate(r[:c]) == utc_date(r[:start_at]), rows)
        @test all(r -> got(r) == iso(utc_date(r[:start_at])), rows)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# A projected ZonedDateTime literal reads back as the same instant on both engines
# `values("z" => Value(zdt))` renders `$1::timestamptz as "z"` on PostgreSQL and `? as "z"` with the
# UTC text on SQLite, and both read a `ZonedDateTime` equal to `zdt`. Before #1175 PostgreSQL bound it
# untyped, so the column came back as text. A `Case` whose `output_field` is `date` takes the date of
# the instant from a zoned `default` (`$3::timestamptz::date`), as `Cast` does.
# Why: a literal reads back as the type that went in, as a `Date`/`Time` literal does (#721), and the
# value a caller gets must not depend on the engine.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a projected ZonedDateTime literal reads back as its instant (#1175)" begin
    for zdt in (TimeZones.ZonedDateTime(DateTime(2021, 1, 1, 0, 30), TimeZones.FixedTimeZone("UTC+2", 7200)),
                TimeZones.ZonedDateTime(DateTime(2021, 3, 28, 15, 0, 0, 250), TimeZones.tz"UTC"))
        q = M.Race.objects
        q.filter("raceid" => 1)
        q.values("z" => Value(zdt))
        z = only(q.list())[:z]
        @test z isa TimeZones.ZonedDateTime
        @test z == zdt
    end
    # A declared type is reached through the instant: `$3::timestamptz::date` on PostgreSQL.
    zdt = TimeZones.ZonedDateTime(DateTime(2021, 1, 1, 0, 30), TimeZones.FixedTimeZone("UTC+2", 7200))
    q = M.Race.objects
    q.filter("raceid" => 1)
    q.values("k" => Case(When("raceid" => 0, then = Value(Date(2000, 1, 1))), default = zdt, output_field = "date"))
    @test Date(string(only(q.list())[:k])[1:10]) == Date(2020, 12, 31)
end

# ─────────────────────────────────────────────────────────────────────────────
# #1387: a number function over a date, a timestamp, a time or a UUID is refused; the numbers it names
# read back on every engine
# `Round("date")`, `Sum("start_at")`, `Avg("time")` and `Round("uuid_token")` raise `QueryBuildError`
# before any SQL runs. SQLite used to read `Round("date")` as the year's digits and `Avg("time")` as the
# hours of the `HH:MM:SS` text, and PostgreSQL failed at the server. The spellings the refusal names
# read the number they mean: `Round(Extract("date", "year"))` is the race's year, `Sum(Extract("time",
# "hour"))` the start hours added up, and `F("raceid__date") - F("driverid__dob")` the driver's age in
# days, on every engine.
# Why: none of these kinds is a number, so no engine had an answer the function means; the remedy must
# work on the live engine, not only build.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1387: a number function over a date, a time or a UUID is refused; the parts it names read back" begin
    for (q, expr) in ((M.Race.objects, Round("date")), (M.Race.objects, Sum("start_at")),
                      (M.Race.objects, Avg("time")), (M.Field_validation_scratch.objects, Round("uuid_token")))
        e = try; q.values("v" => expr).list(); nothing; catch err; err; end
        @test e isa PormG.QueryBuildError && occursin("(#1387)", sprint(showerror, e))
    end
    r = only(M.Race.objects.filter("raceid" => 1).values("date", "y" => Round(Extract("date", "year"))).list())
    @test r[:y] == year(r[:date])
    timed = M.Race.objects.filter("year" => 2009, "time__@isnull" => false).values("time").list()
    @test !isempty(timed)
    total = only(M.Race.objects.filter("year" => 2009, "time__@isnull" => false).
        values("h" => Sum(Extract("time", "hour"))).list())[:h]
    @test total == sum(hour(t[:time]) for t in timed)
    a = only(M.Result.objects.filter("resultid" => 1).
        values("raceid__date", "driverid__dob", "days" => F("raceid__date") - F("driverid__dob")).list())
    @test a[:days] == Dates.value(a[:raceid__date] - a[:driverid__dob])
end

# ─────────────────────────────────────────────────────────────────────────────
# #1456: a duration filter on a `Cast(<duration>, "interval")` alias matches what the column filter matches
# Expected: on PostgreSQL and MySQL, `values("v" => Cast("fastestlaptime", "interval")).filter("v__@gt"
# => Minute(1) + Second(30))` returns the same `resultid`s as `filter("fastestlaptime__@gt" => …)`, and
# the threshold splits the fastest laps, so a filter matching every positive duration would show. On
# MySQL the alias used to bind `"00:01:30"` against the BIGINT microsecond column, which compares as 0
# and matched every lap. SQLite has no interval cast and raises `BackendCapabilityError` (#822).
# Why it matters: the row set is the meaning; the column filter is the oracle for it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1456: a duration filter on a Cast(<duration>, \"interval\") alias returns the column filter's rows" begin
    threshold = Minute(1) + Second(30)
    if by_engine(sqlite = true, postgres = false, mysql = false)   # SQLite has no interval cast (#822)
        q = M.Result.objects
        q.values("resultid", "v" => Cast("fastestlaptime", "interval"))
        @test_throws PormG.BackendCapabilityError q.list()
    else
        by_column = Set(r[:resultid] for r in M.Result.objects.filter("fastestlaptime__@gt" => threshold).
                                                     values("resultid").list(:dict))
        timed = M.Result.objects.filter("fastestlaptime__@isnull" => false).count()
        # The threshold splits the laps: some above, some at or below it.
        @test 0 < length(by_column) < timed
        q = M.Result.objects
        q.values("resultid", "v" => Cast("fastestlaptime", "interval"))
        q.filter("v__@gt" => threshold)
        # The same results, not only as many.
        @test Set(r[:resultid] for r in q.list(:dict)) == by_column
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1457: `Extract(x, "epoch")` reads back as a decimal, and its quotient keeps the fraction
# Expected: on PostgreSQL (`EXTRACT(EPOCH FROM "Tb"."start_at")::numeric`) and MySQL
# (`TIMESTAMPDIFF(MICROSECOND, '1970-01-01 00:00:00', …) / 1000000`), the seconds since 1970 of each
# race's `start_at` read back as a `Decimal` equal to the instant computed in Julia, and `… / 2` as half
# of it, fraction kept (MySQL refused that quotient before #1457). SQLite has no `EPOCH` part and raises
# `BackendCapabilityError`. Why it matters: PormG states `EPOCH` is a decimal on every engine that has
# it; this is the value, checked against Julia rather than against another engine.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1457: Extract(start_at, \"epoch\") reads back as the decimal seconds since 1970" begin
    if by_engine(sqlite = true, postgres = false, mysql = false)   # SQLite has no EPOCH part
        q = M.Race.objects
        q.values("raceid", "e" => Extract("start_at", "epoch"))
        @test_throws PormG.BackendCapabilityError q.list()
    else
        to_utc(z) = z isa TimeZones.ZonedDateTime ? DateTime(TimeZones.astimezone(z, TimeZones.tz"UTC")) : DateTime(z)
        q = M.Race.objects
        q.filter("start_at__@isnull" => false)
        q.values("raceid", "start_at", "e" => Extract("start_at", "epoch"), "h" => Extract("start_at", "epoch") / 2)
        q.order_by("raceid")
        rows = q.list(:dict)
        @test length(rows) > 100
        for r in rows
            # The instant's seconds since 1970, exact: the fixture's start times are whole seconds.
            want = Dates.value(to_utc(r[:start_at]) - DateTime(1970)) ÷ 1000
            @test r[:e] isa PormG.QueryBuilder.Decimals.Decimal
            # Compared as `Float64`, exact here: whole seconds and their halves, far below 2^53.
            @test Float64(r[:e]) == want
            @test Float64(r[:h]) == want / 2
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1552: `MILLISECONDS`, `MICROSECONDS` and `JULIAN` read back as the decimals PormG states for them
# Expected, on race 1 shifted by 1.5 s (`F("start_at") + Millisecond(1500)`, 06:00:01.500 UTC on
# 2009-03-29): `MILLISECONDS` reads the `Decimal` 1500 and `MICROSECONDS` the `Decimal` 1500000 on
# PostgreSQL (`EXTRACT(… FROM …)::numeric`) and MySQL (`EXTRACT(SECOND_MICROSECOND …) / 1000`, `CAST(… AS
# DECIMAL(65,0))`); `JULIAN` of the race's date is the whole `Decimal` 2454920 and of its start the
# day's fraction, 2454920.25, on PostgreSQL. SQLite has none of the three parts and raises
# `BackendCapabilityError`. Why it matters: the walk names them decimals (#1552), so the read must be one
# on every driver, and `JULIAN` over a timestamp must keep the fraction that makes `Concat` refuse it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "#1552: Extract's sub-second parts and JULIAN read back as decimals" begin
    shifted = F("start_at") + Millisecond(1500)
    if by_engine(sqlite = true, postgres = false, mysql = false)   # SQLite has none of the three parts
        for part in ("milliseconds", "microseconds", "julian")
            q = M.Race.objects
            q.values("raceid", "v" => Extract("start_at", part))
            @test_throws PormG.BackendCapabilityError q.list()
        end
    else
        q = M.Race.objects
        q.filter("raceid" => 1)
        q.values("ms" => Extract(shifted, "milliseconds"), "us" => Extract(shifted, "microseconds"))
        row = only(q.list())
        @test row[:ms] isa PormG.QueryBuilder.Decimals.Decimal && row[:ms] == 1500
        @test row[:us] isa PormG.QueryBuilder.Decimals.Decimal && row[:us] == 1500000
        if by_engine(postgres = true, mysql = false, sqlite = false)   # MySQL has no JULIAN part
            q = M.Race.objects
            q.filter("raceid" => 1)
            q.values("jd" => Extract("date", "julian"), "jt" => Extract("start_at", "julian"))
            row = only(q.list())
            @test row[:jd] isa PormG.QueryBuilder.Decimals.Decimal && row[:jd] == 2454920
            @test row[:jt] isa PormG.QueryBuilder.Decimals.Decimal && Float64(row[:jt]) == 2454920.25
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# D5 (#1034): a zero-scale cast in `Concat` writes the integer, where it builds
# A cast to `numeric(p,0)` is a whole number. PostgreSQL (`CONCAT($1::text, ("Tb"."grid")::numeric(2,0))`)
# and MySQL round it and write the integer; SQLite's cast to NUMERIC keeps a REAL as it is, so it writes
# a whole float as `10.0`, and writes the integer only over an integer. Expected, on the first 50
# results: `Concat(Value("#"), Cast("grid", "numeric(2,0)"))` reads `#<grid>` on every engine;
# `Cast(Floor("points"), "numeric(10,0)")` in `Concat` reads `#<points rounded down>` on PostgreSQL and
# MySQL and raises `QueryBuildError` on SQLite; cast to an integer first, it reads the same on every
# engine. The expected text is built in Julia from the columns. Why it matters: before D5 every one of
# these was refused on every engine, and on SQLite the float's `10.0` must not pass as `10`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "D5 (#1034): Concat over a zero-scale cast writes the integer where it builds" begin
    base() = (q = M.Result.objects; q.filter("resultid__@lte" => 50); q.order_by("resultid"); q)
    q = base()
    q.values("resultid", "grid", "points",
             "g" => Concat(Value("#"), Cast("grid", "numeric(2,0)")),
             "i" => Concat(Value("#"), Cast(Cast(Floor("points"), "numeric(10,0)"), PormG.Models.IntegerField())))
    df = q |> DataFrame
    @test nrow(df) == 50
    @test isempty([r.resultid for r in eachrow(df) if r.g != "#$(r.grid)"])
    @test isempty([r.resultid for r in eachrow(df) if r.i != "#$(Int(floor(r.points)))"])
    floor_cast = () -> (q = base(); q.values("resultid", "points", "f" => Concat(Value("#"), Cast(Floor("points"), "numeric(10,0)"))); q |> DataFrame)
    by_engine(
        postgres = () -> (df = floor_cast(); @test isempty([r.resultid for r in eachrow(df) if r.f != "#$(Int(floor(r.points)))"])),
        mysql = () -> (df = floor_cast(); @test isempty([r.resultid for r in eachrow(df) if r.f != "#$(Int(floor(r.points)))"])),
        sqlite = () -> (@test_throws PormG.QueryBuildError floor_cast()),
    )()
end
