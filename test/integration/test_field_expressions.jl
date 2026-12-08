# julia -t auto --project=test/integration test/integration/test_field_expressions.jl
if !isdefined(Main, :PormG)
    include("common_setup.jl")
end

@testset "Field Expressions in Read Queries" begin
  @testset "Field-to-field filters and aggregate aliases" begin
    # This is the core read-side integration case for F().
    # It verifies that field-to-field comparisons survive join traversal,
    # while the aggregate alias filter is promoted to HAVING instead of WHERE.
    query = M.Result.objects
    query.filter(
      F("driverid__dob__@day") == F("raceid__date__@day"),
      F("driverid__dob__@month") == F("raceid__date__@month"),
      "min_grid__@gt" => 0,
    )
    query.values(
      "raceid__circuitid__name",
      "raceid__date",
      "driverid__forename",
      "constructorid__name",
      "count_grid" => Count("grid"),
      "max_grid" => Max("grid"),
      "min_grid" => Min("grid"),
    )
    query.order_by("min_grid", "-raceid__date")
    # insp = query |> inspect_query
    # @info insp[:sql_text]

    df = query |> DataFrame
    @test size(df, 1) == 75
    @test df[1, :raceid__circuitid__name] == "Nürburgring"
    @test df[1, :driverid__forename] == "Mika"
  end

  @testset "Arithmetic projections" begin
    # Arithmetic on F() should remain database-side when projected through values().
    # These checks cover subtraction, multiplication, division, and nested expressions.
    query = M.Result.objects
    query.values(
      "resultid",
      "points",
      "grid",
      "p_minus_one" => F("points") - 1,
      "p_times_two" => F("points") * 2,
      "p_div_two" => F("points") / 2.0,
      "composite" => (F("points") + F("grid")) / 2,
    )
    query.filter("points__@gt" => 20)
    query.order_by("resultid")
    query.limit(5)
    df = query |> DataFrame
    insp = query |> inspect_query
    @info insp[:sql_text]

    @test size(df, 1) == 5
    @test df[1, :p_minus_one] == df[1, :points] - 1
    @test df[1, :p_times_two] == df[1, :points] * 2
    @test df[1, :p_div_two] == df[1, :points] / 2.0
    @test df[1, :composite] == (df[1, :points] + df[1, :grid]) / 2
  end

  @testset "Date arithmetic with Q and Case" begin
    # This exercises a more realistic expression tree:
    # F(date) +/- integer day arithmetic inside Q(), then wrapped in Case/When,
    # then aggregated with Sum(). If this fails, the issue is usually in the
    # expression compiler rather than in plain function support.
    query = M.Result.objects
    # `"raceid__year"` (the race's year through the ForeignKey), not `"raceid__@year"` (the `@year`
    # transform on the integer key). The transform spelling used to resolve to this column by
    # accident — its memo key collided with the `raceid__year` projection below and the filter
    # path reused the projection's text; #586 renders a transform as written, which on an integer
    # key PostgreSQL rejects and SQLite evaluates to NULL.
    query.filter(
      "raceid__year" => 2024,
      Q(
        F("raceid__date") > F("driverid__dob") + 30,
        F("raceid__date") <= F("driverid__dob") + 10957,
      ),
    )
    query.values(
      "raceid__year",
      "driverid__surname",
      "driverid__dob",
      "is_within_range" => Sum(
        Case(
          When(
            Q(
              F("raceid__date") > F("driverid__dob") + 30,
              F("raceid__date") <= F("driverid__dob") + 10957,
            ),
            then=1,
          ),
          default=0,
        )
      ),
    )
    query.order_by("driverid__surname")
    query.limit(10)
    df = query |> DataFrame

    @test size(df, 1) > 0
    @test "is_within_range" in names(df)
    @test all(.!ismissing.(df.is_within_range))
  end

  @testset "Case over F date comparison" begin
    # This is the compact form of the previous pattern.
    # It protects the branch where When(Q(F(...) <= F(...) + days)) is used
    # directly in a projection without the extra outer filter.
    query = M.Result.objects
    query.filter("driverid__forename" => "Mika")
    query.values(
      "raceid__circuitid__name",
      "until_30_years" => Sum(
        Case(
          When(Q(F("raceid__date") <= F("driverid__dob") + 10950), then=1),
          default=0,
        )
      ),
    )
    df = query |> DataFrame
    @test size(df, 1) > 0
    @test "until_30_years" in names(df)
  end

  @testset "Aggregate F arithmetic reaches HAVING" begin
    # This is intentionally inspection-driven instead of only result-driven.
    # The critical behavior is not just returning rows, but proving that an
    # aggregate arithmetic alias remains an aggregate expression and is emitted
    # in HAVING after GROUP BY.
    query = M.Result.objects
    query.values(
      "constructorid__name",
      "points_per_entry" => Sum("points") / Count("resultid"),
    )
    query.filter("points_per_entry__@gt" => 5)

   
    df = query |> DataFrame
    # insp = query |> inspect_query
    # @info insp[:sql_text]

    @test size(df, 1) == 3
    # Use issetequal to check for existence regardless of row order
    @test issetequal(df.constructorid__name, ["Red Bull", "Mercedes", "Brawn"])
    @test all(df.points_per_entry .> 5)
    @test all(df.points_per_entry .< 12)
  end

  @testset "Non-aggregate F() filter stays in WHERE (not HAVING)" begin
    # Inverse of the HAVING promotion test.
    # A plain (non-aggregate) F-to-F comparison must remain in the WHERE clause.
    # If the ORM incorrectly promotes it, the generated SQL would be invalid.
    query = M.Result.objects
    query.filter(F("points") > F("grid"))
    query.values("resultid", "points", "grid")
    query.order_by("resultid")
    query.limit(10)

    # insp = query |> inspect_query
    # @info insp[:sql_text]
    df = query |> DataFrame

    @test df.resultid == [1, 2, 5, 23, 24, 26, 45, 46, 47, 67]
    @test df.grid == [1, 5, 3, 2, 4, 3, 2, 4, 1, 1]
  end

  @testset "Creating a new column with F() arithmetic in values()" begin
    # This tests that we can create a new projected column by doing arithmetic on F() expressions.
    # The generated SQL should perform the arithmetic in the SELECT clause, not in a subquery or client-side.
    query = M.Result.objects
    query.values(
      "resultid",
      "points",
      "grid",
      "points_plus_grid" => F("points") + F("grid"),
      "points_times_grid" => F("points") * F("grid"),
      "points_div_grid" => F("points") / F("grid"),
      "points_minus_grid" => F("points") - F("grid"),      
    )
    query.filter("points__@gt" => 15)
    query.order_by("resultid")
    query.limit(5)

    # insp = query |> inspect_query
    # @info insp[:sql_text]
    df = query |> DataFrame

    df.points_div_grid = round.(df.points_div_grid, digits=1)

    @test df.points_plus_grid == [28.0, 20.0, 29.0, 27.0, 28.0]
    @test df.points_times_grid == [75.0, 36.0, 100.0, 162.0, 75.0]
    @test df.points_div_grid == [8.3, 9.0, 6.2, 2.0, 8.3]
    @test df.points_minus_grid == [22.0, 16.0, 21.0, 9.0, 22.0]
  end

  @testset "OR-logic with F expressions (Q | Q)" begin
    # Tests that F-expression comparisons survive OR composition.
    # Q(...) | Q(...) must produce an OR branch in the WHERE clause,
    # not two separate AND conditions.
    query = M.Result.objects
    query.filter(
      Q(F("points") > 20), Q(F("grid") == 1),
    )
    query.values("resultid", "points", "grid")
    query.order_by("resultid")
    query.limit(20)

    insp = query |> inspect_query
    @info insp[:sql_text]
    df = query |> DataFrame
   
    @test size(df, 1) == 20
    @test all(
      coalesce.(df.points, 0.0) .> 20 .| (coalesce.(df.grid, -1) .== 1)
    )
  end

  @testset "F() inequality (!=) field comparison" begin
    # Exercises the != operator overload on FExpression.
    # We look for drivers who raced for a constructor of a different nationality —
    # a realistic cross-column inequality that cannot be expressed with a plain value filter.
    query = M.Result.objects
    query.filter(F("driverid__nationality") != F("constructorid__nationality"))
    query.values(
      "resultid",
      "driverid__surname",
      "driverid__nationality",
      "constructorid__name",
      "constructorid__nationality",
    )
    query.order_by("resultid")
    query.limit(10)

    inspection = PormG.QueryBuilder.inspect_query(query)
    sql_text = inspection[:sql_text]
    df = query |> DataFrame

    # The != operator must appear as <> or != in the generated SQL.
    @test occursin("<>", sql_text) || occursin("!=", sql_text)
    @test size(df, 1) > 0
    # All returned rows must have different nationalities between driver and constructor.
    @test all(df.driverid__nationality .!= df.constructorid__nationality)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Field Expressions: a Date / DateTime literal as a comparison operand (#494)
#
# All twelve `F` / `Joined` comparison overloads accepted `Dates.Date` and `Dates.DateTime` at
# dispatch and then died in the `FExpression` constructor with a bare `MethodError`. #494 accepts
# them, and this is the half no mock can prove: the literal is bound through the field's own
# formatter, and whether that representation MATCHES what the column holds is a driver round-trip
# question. On SQLite in particular a raw bind would compare a Julia `Date` against the TEXT the
# column stores and return the wrong rows silently — so what is asserted here is the ROW SET, not
# the SQL, cross-checked against the pair spelling that has always worked.
# ─────────────────────────────────────────────────────────────────────────────
@testset "F comparisons accept a Date literal (#494)" begin
  cutoff = Dates.Date(1970, 1, 1)

  @testset "an F date comparison returns the rows the pair spelling returns" begin
    # The oracle is the suffix filter: it is the documented workaround, it predates #494, and it
    # binds through the same formatter — so agreement proves the new path binds the same bytes
    # against real data rather than merely rendering.
    fexpr = M.Driver.objects
    fexpr.filter(F("dob") >= cutoff)
    fexpr.values("driverid", "surname", "dob")
    fexpr.order_by("driverid")

    pair = M.Driver.objects
    pair.filter("dob__@gte" => cutoff)
    pair.values("driverid", "surname", "dob")
    pair.order_by("driverid")

    df_f = fexpr |> DataFrame
    df_p = pair |> DataFrame

    @test size(df_f, 1) > 0                      # a vacuous empty set would match trivially
    @test size(df_f, 1) == size(df_p, 1)
    @test df_f.driverid == df_p.driverid

    # Independently recomputed, so the two spellings agreeing on a WRONG set still fails: every row
    # returned must genuinely satisfy the predicate, read back from the driver.
    @test all(d -> Dates.Date(string(d)) >= cutoff, skipmissing(df_f.dob))

    # And the complement is non-empty, so the filter is doing work at all.
    older = M.Driver.objects
    older.filter(F("dob") < cutoff)
    older.values("driverid")
    @test size(older |> DataFrame, 1) > 0
  end

  @testset "a date literal on the right of an arithmetic expression" begin
    # The shape that needs `F` — the suffix API cannot put arithmetic on the left. It also proves
    # the #25 duration operand and the #494 comparison operand coexist in ONE expression, which is
    # exactly the split that produced the bug.
    query = M.Driver.objects
    query.filter(F("dob") + Dates.Year(18) <= Dates.Date(1950, 5, 13))
    query.values("driverid", "surname", "dob")
    df = query |> DataFrame

    @test size(df, 1) > 0
    # Every returned driver had turned 18 by that date — recomputed in Julia from the stored value.
    @test all(d -> Dates.Date(string(d)) + Dates.Year(18) <= Dates.Date(1950, 5, 13),
              skipmissing(df.dob))
  end

  @testset "the Joined family binds the same way against the joined copy" begin
    # `Joined(...)` reaches its column through a `cjoin_on` copy, and picks its formatter from the
    # memoized field rather than from the model — a code path with no equivalent on the `F` side.
    # Newest code in the change, so it gets a real round-trip rather than mock coverage alone.
    joined = M.Result.objects
    joined.cjoin_on("Race", alias = "r", on = [Joined("r", "raceid") == F("raceid")])
    joined.filter(Joined("r", "date") >= Dates.Date(1991, 1, 1),
                  Joined("r", "date") <  Dates.Date(1992, 1, 1))
    joined.values("resultid")
    joined.order_by("resultid")

    # The oracle is the ordinary field-path filter for the same season — a different resolver
    # reaching the same rows.
    control = M.Result.objects
    control.filter("raceid__year" => 1991)
    control.values("resultid")
    control.order_by("resultid")

    df_j = joined |> DataFrame
    df_c = control |> DataFrame
    @test size(df_j, 1) > 0
    @test df_j.resultid == df_c.resultid
  end

  @testset "a DateTimeField round-trips through an F comparison" begin
    # The `DateField` cases above exercise `format_date_sql`; this one exercises
    # `format_timezone_sql`'s canonical UTC string, which is the representation SQLite stores as
    # TEXT and compares lexicographically — so a wrong bind here is silent wrong rows, and no mock
    # can prove the round-trip.
    #
    # Its own row, created and deleted here: the fixture's only TIMESTAMP columns live on scratch
    # tables other tests truncate, so borrowing their contents would couple this test to run order.
    label = "fx494_dt_probe"
    marker = Dates.DateTime(2031, 7, 4, 12, 30, 0)

    # Pre-emptive cleanup BEFORE the try, matching the other two writers of this table
    # (`test_allocate_primary_keys_sqlite.jl`, `test_bulk_copy.jl`). `label` is `unique = true`, so a
    # row stranded by a killed run — the `finally` below never reached — would otherwise fail the
    # `create` with a UNIQUE violation and cost a red run before self-healing.
    cleanup = M.Django_contract_scratch.objects
    cleanup.filter("label" => label)
    cleanup.exists() && cleanup.delete()

    try
      M.Django_contract_scratch.objects.create("label" => label, "event_time" => marker)

      # Strictly-after and strictly-before bracket the stored instant from both sides, so a bind that
      # landed on the wrong representation cannot satisfy both.
      hit = M.Django_contract_scratch.objects
      hit.filter(F("event_time") >= marker, F("event_time") <= marker, "label" => label)
      hit.values("label", "event_time")
      @test size(hit |> DataFrame, 1) == 1

      miss = M.Django_contract_scratch.objects
      miss.filter(F("event_time") > marker, "label" => label)
      @test size(miss.values("label") |> DataFrame, 1) == 0

      # And the pair spelling agrees, which is the same oracle the unit tests use.
      pair = M.Django_contract_scratch.objects
      pair.filter("event_time__@gte" => marker, "label" => label)
      @test size(pair.values("label") |> DataFrame, 1) == 1
    finally
      M.Django_contract_scratch.objects.filter("label" => label).delete()
    end
  end

  @testset "date arithmetic compares against stored values (#527)" begin
    # The half no mock can prove, and the half #494 deliberately left out of scope: not which bytes
    # are BOUND, but whether the rendered expression lands in a representation the column actually
    # holds.
    #
    # On SQLite it did not. `F(ts) + Day(1)` rendered through `datetime(...)`, whose
    # `YYYY-MM-DD HH:MM:SS` output can never equal the canonical `...T...+00:00` a DateTimeField
    # stores — and since SQLite compares TEXT and a space (0x20) sorts below `T` (0x54), the wrapped
    # value was ALWAYS less than the same instant in stored form. So `=` matched nothing and `<`/`>`
    # were systematically biased, silently, while PostgreSQL (comparing real timestamps) returned the
    # right rows. Everything below is asserted identically on both engines for that reason: the
    # defect was a cross-backend divergence, and a test that only ran on one could not see it.
    #
    # Its own row, created and deleted here, for the reason the #494 DateTimeField case states: the
    # fixture's only TIMESTAMP columns live on scratch tables other tests truncate.
    label  = "fx527_arith_probe"
    marker = Dates.DateTime(2031, 7, 4, 12, 30, 0)
    marker_day  = Dates.Date(2031, 7, 4)
    plus_one    = marker + Dates.Day(1)
    minus_one   = marker - Dates.Day(1)

    cleanup = M.Django_contract_scratch.objects
    cleanup.filter("label" => label)
    cleanup.exists() && cleanup.delete()

    try
      M.Django_contract_scratch.objects.create(
        "label" => label, "event_time" => marker, "event_date" => marker_day)

      # 1. Equality against the shifted instant. This is the acceptance case, and it returned ZERO
      #    rows on SQLite before the fix — for every row, not just this one.
      hit = M.Django_contract_scratch.objects
      hit.filter(F("event_time") + Dates.Day(1) == plus_one, "label" => label)
      @test size(hit.values("label") |> DataFrame, 1) == 1

      # And the shift is real, not a no-op the equality would satisfy anyway.
      wrong = M.Django_contract_scratch.objects
      wrong.filter(F("event_time") + Dates.Day(1) == marker, "label" => label)
      @test size(wrong.values("label") |> DataFrame, 1) == 0

      # The subtraction mirror, so the sign is exercised on the equality path and not only on the
      # ordering ones below.
      back = M.Django_contract_scratch.objects
      back.filter(F("event_time") - Dates.Day(1) == minus_one, "label" => label)
      @test size(back.values("label") |> DataFrame, 1) == 1

      # 2. Ordering is not biased — and the shift has to be SUB-DAY to show it. The old rendering
      #    compared `YYYY-MM-DD HH:MM:SS` against `YYYY-MM-DDTHH:MM:SS.sss+00:00` character by
      #    character, so as long as the calendar dates differed the comparison happened to land on
      #    the date digits and come out right. The bias only surfaces once the two strings agree up
      #    to the separator, where a space (0x20) loses to `T` (0x54) regardless of the clock.
      #
      #    `event_time + 1 hour` is strictly AFTER the marker, on the same calendar day. Before the
      #    fix this pair was inverted: the `<` returned the row and the `>` did not.
      biased = M.Django_contract_scratch.objects
      biased.filter(F("event_time") + Dates.Hour(1) < marker, "label" => label)
      @test size(biased.values("label") |> DataFrame, 1) == 0

      unbiased = M.Django_contract_scratch.objects
      unbiased.filter(F("event_time") + Dates.Hour(1) > marker, "label" => label)
      @test size(unbiased.values("label") |> DataFrame, 1) == 1

      # The mirror image on the same day, so "always greater" would fail here too.
      earlier = M.Django_contract_scratch.objects
      earlier.filter(F("event_time") - Dates.Hour(1) < marker, "label" => label)
      @test size(earlier.values("label") |> DataFrame, 1) == 1

      later = M.Django_contract_scratch.objects
      later.filter(F("event_time") - Dates.Hour(1) > marker, "label" => label)
      @test size(later.values("label") |> DataFrame, 1) == 0

      # Whole days across a date boundary, which is the case the old rendering got RIGHT — kept as a
      # control so a fix that broke coarse ordering to fix fine ordering would still fail.
      after = M.Django_contract_scratch.objects
      after.filter(F("event_time") + Dates.Day(1) > marker, "label" => label)
      @test size(after.values("label") |> DataFrame, 1) == 1

      before = M.Django_contract_scratch.objects
      before.filter(F("event_time") - Dates.Day(1) < marker, "label" => label)
      @test size(before.values("label") |> DataFrame, 1) == 1

      # Bracketing the shifted instant from both sides at once — a single comparison that landed on
      # the wrong representation cannot satisfy both halves.
      bracket = M.Django_contract_scratch.objects
      bracket.filter(F("event_time") + Dates.Day(1) >= plus_one,
                     F("event_time") + Dates.Day(1) <= plus_one, "label" => label)
      @test size(bracket.values("label") |> DataFrame, 1) == 1

      # 3. The integer-days spelling is the same defect one branch over: guarded by a check that
      #    answers `true` for TIMESTAMP, it truncated a DateTimeField to a calendar date.
      int_days = M.Django_contract_scratch.objects
      int_days.filter(F("event_time") + 1 == plus_one, "label" => label)
      @test size(int_days.values("label") |> DataFrame, 1) == 1

      # 4. The projected value, which is what makes this a representation fix rather than a
      #    comparison fix. On SQLite the alias comes back as raw TEXT — an expression alias is never
      #    in the DateTime-coercion set, which only covers aliases naming a plain column — and that
      #    TEXT is the thing under test: it must be byte-identical to what the column itself would
      #    hold for that instant. Asserting a round-trip through the canonicalizer instead would be
      #    theater, because `validate_timezone` accepts the OLD space-separated output too and
      #    repairs it; only the literal comparison fails against the old rendering.
      proj = M.Django_contract_scratch.objects
      proj.filter("label" => label)
      proj.values("label", "next_day" => F("event_time") + Dates.Day(1))
      row = proj |> DataFrame
      @test size(row, 1) == 1
      shifted = row[1, :next_day]
      if shifted isa AbstractString
        @test shifted == Models.format_timezone_sql(plus_one)
      else
        # PostgreSQL returns a typed value, so the claim there is that it denotes the same instant.
        @test Models.format_timezone_sql(shifted) == Models.format_timezone_sql(plus_one)
      end

      # 5. A sub-day duration on a DateField. `date + interval` is a timestamp in standard SQL, so
      #    this has a correct answer — but the literal used to bind the column's calendar date
      #    against a timestamp-valued expression, which matched nothing on EITHER engine.
      subday = M.Django_contract_scratch.objects
      subday.filter(F("event_date") + Dates.Hour(6) == Dates.DateTime(2031, 7, 4, 6, 0, 0),
                    "label" => label)
      @test size(subday.values("label") |> DataFrame, 1) == 1

      # …and the same expression against a different hour must not match, so the row above is not
      # matching for some representation-independent reason.
      subday_miss = M.Django_contract_scratch.objects
      subday_miss.filter(F("event_date") + Dates.Hour(6) == Dates.DateTime(2031, 7, 4, 7, 0, 0),
                         "label" => label)
      @test size(subday_miss.values("label") |> DataFrame, 1) == 0
    finally
      M.Django_contract_scratch.objects.filter("label" => label).delete()
    end
  end

  @testset "a DateTime literal against a DateField truncates, as the pair spelling does" begin
    # `format_date_sql` coerces a `DateTime` to its calendar date on both paths. If the F path bound
    # a timestamp string instead, SQLite would return no rows at all and PostgreSQL would still
    # match — a divergence only a live run on both engines can catch.
    fexpr = M.Driver.objects
    fexpr.filter(F("dob") >= Dates.DateTime(1970, 1, 1, 13, 45))
    fexpr.values("driverid")
    fexpr.order_by("driverid")

    pair = M.Driver.objects
    pair.filter("dob__@gte" => Dates.Date(1970, 1, 1))
    pair.values("driverid")
    pair.order_by("driverid")

    df_f = fexpr |> DataFrame
    df_p = pair |> DataFrame
    # Non-empty first: two empty frames would satisfy the equality below and prove nothing.
    @test size(df_f, 1) > 0
    @test df_f.driverid == df_p.driverid
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #801: subtracting two dates returns a day count on both engines.
# SQLite stores a DATE as TEXT, and `-` on TEXT subtracted the YEARS — `(date + 30 days) - date`
# was 0 on SQLite and 30 on PostgreSQL. Every value here is recomputed in Julia from the stored
# dates, so the two engines agreeing on a wrong number still fails. A timestamp difference reads back
# as a `CompoundPeriod` on both engines (#814).
# ─────────────────────────────────────────────────────────────────────────────
@testset "Subtracting two dates (#801)" begin
  @testset "a whole-day shift minus its own date is the shift" begin
    # The issue's repro, verbatim: race 1 (2009-03-29), shifted 30 days, minus itself.
    query = M.Race.objects
    query.filter("raceid" => 1)
    query.values("gap" => (F("date") + Dates.Day(30)) - F("date"))
    df = query |> DataFrame
    @test size(df, 1) == 1
    @test df[1, :gap] == 30
  end

  @testset "a joined difference equals the day count Julia computes" begin
    # Each driver's age in days at the race — two DateFields on two joined models. The oracle is
    # `Dates.value(date - dob)` over the same rows, read back as plain dates.
    query = M.Result.objects
    query.filter("raceid__year" => 2009)
    query.values("resultid", "raceid__date", "driverid__dob",
                 "age_days" => F("raceid__date") - F("driverid__dob"))
    query.order_by("resultid")
    df = query |> DataFrame
    @test size(df, 1) > 0
    expected = [Dates.value(Dates.Date(string(r)) - Dates.Date(string(d)))
                for (r, d) in zip(df.raceid__date, df.driverid__dob)]
    @test df.age_days == expected
    # A day count, not a year difference: every driver is at least 17 years old at a race.
    @test all(>(17 * 365), df.age_days)
  end

  @testset "a day count filters against an integer" begin
    # `(date - dob) > N` raised before #801 on both engines (the literal was bound through the
    # DateField's formatter). The oracle is the Julia-side filter over the same season.
    threshold = 30 * 365
    fexpr = M.Result.objects
    fexpr.filter("raceid__year" => 2009, (F("raceid__date") - F("driverid__dob")) > threshold)
    fexpr.values("resultid")
    fexpr.order_by("resultid")

    all_rows = M.Result.objects
    all_rows.filter("raceid__year" => 2009)
    all_rows.values("resultid", "raceid__date", "driverid__dob")
    all_rows.order_by("resultid")
    df_all = all_rows |> DataFrame
    keep = [Dates.value(Dates.Date(string(r)) - Dates.Date(string(d))) > threshold
            for (r, d) in zip(df_all.raceid__date, df_all.driverid__dob)]

    df_f = fexpr |> DataFrame
    # Both halves non-empty, so the filter is doing work and the equality is not vacuous.
    @test 0 < size(df_f, 1) < size(df_all, 1)
    @test df_f.resultid == df_all.resultid[keep]
  end

  # #814: an interval on BOTH engines now. SQLite renders the DurationField text and reads it back
  # through the same #581 pin, so every value here is the same `CompoundPeriod` on either engine.
  @testset "a timestamp difference is an interval on both engines (#814)" begin
    # Race 1's `start_at` is seeded as 2009-03-29T06:00 over a `date` of 2009-03-29.
    query = M.Race.objects
    query.filter("raceid" => 1)
    query.values("since_midnight" => F("start_at") - F("date"),
                 # Negative: the sign is carried, not lost to `abs`.
                 "until_start" => F("date") - F("start_at"),
                 # Past 100 hours: hours are never folded into days, as a DurationField stores them.
                 "five_days_on" => (F("start_at") + Dates.Day(5)) - F("date"),
                 # A sub-second part survives the millisecond round trip.
                 "with_ms" => (F("start_at") + Dates.Millisecond(250)) - F("date"))
    df = query |> DataFrame
    @test size(df, 1) == 1
    @test df[1, :since_midnight] isa Dates.CompoundPeriod   # the #581 pin, on every engine
    @test df[1, :since_midnight] == Dates.Hour(6)
    @test df[1, :until_start] == -Dates.Hour(6)
    @test df[1, :five_days_on] == Dates.Hour(126)
    @test df[1, :with_ms] == Dates.Hour(6) + Dates.Millisecond(250)
  end

  @testset "a timestamp difference equals the interval Julia computes (#814)" begin
    # Every 2009 race with a start time. The oracle is `start_at - DateTime(date)` per row, in
    # milliseconds, compared against the read-back period converted the same way.
    query = M.Race.objects
    query.filter("year" => 2009, "start_at__@isnull" => false)
    query.values("raceid", "date", "start_at", "gap" => F("start_at") - F("date"))
    query.order_by("raceid")
    df = query |> DataFrame
    @test size(df, 1) > 1
    expected = [Dates.value(Dates.DateTime(s) - Dates.DateTime(Dates.Date(d))) for (s, d) in zip(df.start_at, df.date)]
    @test all(g -> g isa Dates.CompoundPeriod, df.gap)
    @test [Dates.toms(g) for g in df.gap] == expected
  end

  @testset "a function, a transform and a date literal are typed sides (#814)" begin
    # Each was a bare `-` before #814: on SQLite the difference of the YEARS. Every value is
    # recomputed in Julia from the same rows.
    query = M.Race.objects
    query.filter("year" => 2009)
    query.values("raceid", "date", "start_at",
                 # A date literal — the season opener — bound as a date on both engines.
                 "since_opener" => F("date") - Dates.Date(2009, 3, 29),
                 # The `@date` transform: a timestamp cut to its date, minus a date.
                 "same_day" => F("start_at__@date") - F("date"))
    query.order_by("raceid")
    df = query |> DataFrame
    @test size(df, 1) > 1
    @test df.since_opener == [Dates.value(Dates.Date(string(d)) - Dates.Date(2009, 3, 29)) for d in df.date]
    @test maximum(df.since_opener) > 200          # days, not years: the season spans months
    @test all(==(0), skipmissing(df.same_day))     # each race starts on its own date

    # An aggregate on each side: the length of the 2009 season, in days.
    span = M.Race.objects
    span.filter("year" => 2009)
    span.values("season_days" => PormG.Functions.Max("date") - PormG.Functions.Min("date"))
    span_df = span |> DataFrame
    @test span_df[1, :season_days] == Dates.value(maximum(Dates.Date.(string.(df.date))) - minimum(Dates.Date.(string.(df.date))))
  end

  @testset "a date literal on the left of `-` is the difference the other way round (#1549)" begin
    # `Date(…) - F("date")` was a raw MethodError. It is the negative of `F("date") - Date(…)`, computed
    # with the literal on the left on every engine (`$1::date - "date"`, `julianday(?) - julianday(…)`,
    # `DATEDIFF(?, …)`). Oracles: the mirror projected from the same rows, and the days recomputed in
    # Julia. A date literal minus a day count (`round`) is that date moved back, as `F("date") - F("round")`
    # moves a race date back (#882).
    opener = Dates.Date(2009, 3, 29)
    query = M.Race.objects
    query.filter("year" => 2009)
    query.values("raceid", "date", "round",
                 "before_opener" => opener - F("date"),
                 "since_opener" => F("date") - opener,
                 "opener_back" => opener - F("round"))
    query.order_by("raceid")
    df = query |> DataFrame
    @test size(df, 1) > 1
    @test df.before_opener == -df.since_opener
    @test df.before_opener == [Dates.value(opener - Dates.Date(string(d))) for d in df.date]
    @test minimum(df.before_opener) < -200          # days, not years, and the sign is the literal's side
    @test Dates.Date.(string.(df.opener_back)) == [opener - Dates.Day(r) for r in df.round]
  end

  @testset "a day count combined with a date is a whole-day shift (#814)" begin
    # `date + (date - opener)` moves each race forward by its own distance from the season opener:
    # a date twice as far from the opener. SQLite added the YEAR to the count before. The oracle is
    # the same shift in Julia; the timestamp case keeps its time of day.
    opener = Dates.Date(2009, 3, 29)
    days_in() = F("date") - opener
    query = M.Race.objects
    query.filter("year" => 2009, "start_at__@isnull" => false)
    query.values("raceid", "date", "start_at",
                 "doubled" => F("date") + days_in(),
                 "count_first" => days_in() + F("date"),
                 "back_to_opener" => F("date") - days_in(),
                 "start_doubled" => F("start_at") + days_in())
    query.order_by("raceid")
    df = query |> DataFrame
    @test size(df, 1) > 1
    dates = Dates.Date.(string.(df.date))
    expected = [d + (d - opener) for d in dates]
    @test Dates.Date.(string.(df.doubled)) == expected
    @test Dates.Date.(string.(df.count_first)) == expected
    @test all(==(opener), Dates.Date.(string.(df.back_to_opener)))
    @test [Dates.DateTime(x) for x in df.start_doubled] ==
          [Dates.DateTime(s) + (d - opener) for (s, d) in zip(df.start_at, dates)]
  end

  @testset "an aggregate side of a timestamp difference is the outer query's (#814)" begin
    # On SQLite the difference is computed in a correlated subquery. An aggregate inside it over the
    # outer query's columns belongs to the OUTER query, so this is the span of the whole season. A
    # window function would not be, and is refused (unit-tested); this pins the case that is allowed.
    span = M.Race.objects
    span.filter("year" => 2009, "start_at__@isnull" => false)
    span.values("season" => PormG.Functions.Max("start_at") - PormG.Functions.Min("start_at"))
    span_df = span |> DataFrame

    rows = M.Race.objects
    rows.filter("year" => 2009, "start_at__@isnull" => false)
    rows.values("start_at")
    starts = [Dates.DateTime(x) for x in (rows |> DataFrame).start_at]
    @test size(span_df, 1) == 1
    @test Dates.toms(span_df[1, :season]) == Dates.value(maximum(starts) - minimum(starts))
  end

  @testset "a timestamp difference compares against a duration (#814)" begin
    # Equality is exact on both engines: the rendered text is the text the literal binds as.
    eq = M.Race.objects
    eq.filter("raceid" => 1, (F("start_at") - F("date")) == Dates.Hour(6))
    eq.values("raceid")
    @test (eq |> DataFrame).raceid == [1]

    ne = M.Race.objects
    ne.filter("raceid" => 1, (F("start_at") - F("date")) != Dates.Hour(6))
    ne.values("raceid")
    @test size(ne |> DataFrame, 1) == 0

    # Ordering. #881 overwrote the SQLite half on purpose: #814 refused it there (the difference was
    # TEXT); it is a millisecond comparison now. Each row here is one text comparison would get wrong
    # or the refusal would have stopped.
    since_midnight() = F("start_at") - F("date")
    for (cmp, want) in ((since_midnight() > Dates.Hour(1), [1]), (since_midnight() < Dates.Hour(1), Int[]),
                        (since_midnight() >= Dates.Hour(6), [1]), (since_midnight() <= Dates.Hour(6), [1]),
                        # "126:00:00" sorts below "99:00:00" as text; it is 126 hours.
                        (((F("start_at") + Dates.Day(5)) - F("date")) > Dates.Hour(99), [1]),
                        # A negative difference sorts by its digits as text ("-06:00:00" > "-05:00:00").
                        ((F("date") - F("start_at")) < -Dates.Hour(5), [1]))
      ord = M.Race.objects
      ord.filter("raceid" => 1, cmp)
      ord.values("raceid")
      @test (ord |> DataFrame).raceid == want
    end
  end

  # #881 — ordering, arithmetic and interval shifts on both engines. On SQLite PormG computes in
  # milliseconds and formats only the finished value; every value is recomputed in Julia from the
  # same rows, in milliseconds.
  @testset "a timestamp difference filters against a duration as Julia does (#881)" begin
    # The field-expressions guide's example: the 2009 races that started after noon UTC.
    after_noon = M.Race.objects
    after_noon.filter("year" => 2009, (F("start_at") - F("date")) > Dates.Hour(12))
    after_noon.values("raceid")
    after_noon.order_by("raceid")

    all_rows = M.Race.objects
    all_rows.filter("year" => 2009, "start_at__@isnull" => false)
    all_rows.values("raceid", "date", "start_at")
    all_rows.order_by("raceid")
    df = all_rows |> DataFrame
    gap_ms = [Dates.value(Dates.DateTime(s) - Dates.DateTime(Dates.Date(string(d)))) for (s, d) in zip(df.start_at, df.date)]
    keep = gap_ms .> 12 * 3_600_000
    got = (after_noon |> DataFrame).raceid
    @test 0 < length(got) < size(df, 1)   # the filter does work, so the equality is not vacuous
    @test got == df.raceid[keep]
  end

  @testset "arithmetic on a timestamp difference equals Julia's (#881)" begin
    d() = F("start_at") - F("date")
    query = M.Race.objects
    query.filter("year" => 2009, "start_at__@isnull" => false)
    query.values("raceid", "date", "start_at",
                 "twice" => d() + d(), "zero" => d() - d(), "doubled" => d() * 2, "doubled_left" => 2 * d(),
                 "halved" => d() / 2, "plus_hour" => d() + Dates.Hour(1),
                 # The field-expressions guide's example: how far each start was from 14:00 UTC.
                 "from_14h" => d() - Dates.Hour(14))
    query.order_by("raceid")
    df = query |> DataFrame
    @test size(df, 1) > 1
    gap = [Dates.value(Dates.DateTime(s) - Dates.DateTime(Dates.Date(string(dd)))) for (s, dd) in zip(df.start_at, df.date)]
    ms(col) = [Dates.toms(x) for x in df[!, col]]
    @test all(x -> x isa Dates.CompoundPeriod, df.twice)
    @test ms(:twice) == 2 .* gap
    @test ms(:zero) == zeros(Int, length(gap))
    @test ms(:doubled) == 2 .* gap
    @test ms(:doubled_left) == 2 .* gap
    @test ms(:halved) == [round(Int, g / 2, RoundNearestTiesAway) for g in gap]
    @test ms(:plus_hour) == gap .+ 3_600_000
    @test ms(:from_14h) == gap .- 14 * 3_600_000
    @test any(<(0), ms(:from_14h))   # a negative interval reads back with its sign
  end

  @testset "a date shifted by a timestamp difference is the timestamp (#881)" begin
    d() = F("start_at") - F("date")
    query = M.Race.objects
    query.filter("year" => 2009, "start_at__@isnull" => false)
    query.values("raceid", "start_at", "date",
                 "date_first" => F("date") + d(), "interval_first" => d() + F("date"),
                 "back" => F("start_at") - d())
    query.order_by("raceid")
    df = query |> DataFrame
    @test size(df, 1) > 1
    starts = [Dates.DateTime(s) for s in df.start_at]
    midnights = [Dates.DateTime(Dates.Date(string(x))) for x in df.date]
    @test [Dates.DateTime(x) for x in df.date_first] == starts
    @test [Dates.DateTime(x) for x in df.interval_first] == starts
    @test [Dates.DateTime(x) for x in df.back] == midnights
  end

  @testset "a DurationField joins interval arithmetic and shifts (#881)" begin
    # The field-expressions guide's example: when each driver's first lap of the 2009 Australian GP
    # ended — the race start plus the lap time. `milliseconds` is the same lap time, as a number.
    query = M.Lap_times.objects
    query.filter("raceid__year" => 2009, "raceid__round" => 1, "lap" => 1)
    query.values("driverid__surname", "milliseconds", "raceid__start_at",
                 "ended_at" => F("raceid__start_at") + F("time"),
                 "doubled" => F("time") * 2,
                 "plus_gap" => F("time") + (F("raceid__start_at") - F("raceid__start_at")))
    df = query |> DataFrame
    @test size(df, 1) > 1
    @test [Dates.DateTime(x) for x in df.ended_at] ==
          [Dates.DateTime(s) + Dates.Millisecond(m) for (s, m) in zip(df.raceid__start_at, df.milliseconds)]
    @test [Dates.toms(x) for x in df.doubled] == 2 .* df.milliseconds
    @test [Dates.toms(x) for x in df.plus_gap] == df.milliseconds

    # A lap time against a difference: both are durations, compared as numbers on both engines.
    under = M.Lap_times.objects
    under.filter("raceid__year" => 2009, "raceid__round" => 1, "lap" => 1,
                 F("time") < (F("raceid__start_at") + Dates.Minute(2)) - F("raceid__start_at"))
    under.values("milliseconds")
    @test sort((under |> DataFrame).milliseconds) == sort(filter(<(120_000), df.milliseconds))
  end

  # #1553 — a duration literal as an interval VALUE. Each lap of the 2009 Australian GP, lap 1 to 3:
  # `lap` (an integer) times 90 seconds, either way round; three minutes split across the lap number; the
  # lap time less a second; two minutes less the lap time; and the race start shifted by the scaled
  # duration. The oracle is the stored `milliseconds` and the lap number, computed in Julia: every value
  # reads back as a `Dates.CompoundPeriod` (a timestamp for the shift), on every engine. A month is a value
  # only on PostgreSQL (`calendar_intervals`): it reads back as the months it is, and SQLite and MySQL
  # refuse it with `BackendCapabilityError`. A lap slower than two minutes makes `from_two` a negative
  # interval with a fraction, which LibPQ read with the fraction's sign lost until #1568.
  @testset "a duration is an interval value: scaled, divided, beside an interval (#1553)" begin
    q = M.Lap_times.objects
    q.filter("raceid__year" => 2009, "raceid__round" => 1, "lap__@lte" => 3)
    q.values("driverid", "lap", "milliseconds", "raceid__start_at",
             "scaled" => F("lap") * Dates.Second(90),
             "flipped" => Dates.Second(90) * F("lap"),
             "split" => Dates.Minute(3) / F("lap"),
             "less" => F("time") - Dates.Second(1),
             "from_two" => Dates.Minute(2) - F("time"),
             "paced_at" => F("raceid__start_at") + F("lap") * Dates.Second(90))
    q.order_by("driverid", "lap")
    df = q |> DataFrame
    @test size(df, 1) > 3
    @test all(x -> x isa Dates.CompoundPeriod, df.scaled)
    @test [Dates.toms(x) for x in df.scaled] == 90_000 .* df.lap
    @test [Dates.toms(x) for x in df.flipped] == 90_000 .* df.lap
    @test [Dates.toms(x) for x in df.split] == [round(Int, 180_000 / l) for l in df.lap]
    @test [Dates.toms(x) for x in df.less] == df.milliseconds .- 1_000
    @test any(<(0), 120_000 .- df.milliseconds)   # the premise of the comment above
    @test [Dates.toms(x) for x in df.from_two] == 120_000 .- df.milliseconds
    @test [Dates.DateTime(x) for x in df.paced_at] ==
          [Dates.DateTime(s) + Dates.Millisecond(90_000 * l) for (s, l) in zip(df.raceid__start_at, df.lap)]

    # Filtered by a scaled duration: the laps slower than 90 seconds per lap number.
    slow = M.Lap_times.objects
    slow.filter("raceid__year" => 2009, "raceid__round" => 1, "lap__@lte" => 3, F("time") > F("lap") * Dates.Second(90))
    slow.values("driverid", "lap")
    slow.order_by("driverid", "lap")
    kept = slow |> DataFrame
    expected = df[df.milliseconds .> 90_000 .* df.lap, [:driverid, :lap]]
    @test (kept.driverid, kept.lap) == (expected.driverid, expected.lap)

    months = M.Lap_times.objects
    months.filter("raceid__year" => 2009, "raceid__round" => 1, "lap__@lte" => 3)
    months.values("lap", "m" => F("lap") * Dates.Month(1))
    months.order_by("lap")
    if by_engine(sqlite = false, postgres = true, mysql = false)
      dm = months |> DataFrame
      @test size(dm, 1) > 3
      @test all(x -> x isa Dates.CompoundPeriod, dm.m)
      @test dm.m == [Dates.CompoundPeriod(Dates.Month(l)) for l in dm.lap]
    else
      err = try months |> DataFrame; nothing catch e; e end
      @test err isa PormG.BackendCapabilityError
    end
  end

  # #1572, #1576 — interval arithmetic with no meaning, and a fraction of a month, are refused when the
  # query is built, on a live connection. Expected: `F("time") + 5` and `F("lap") + F("time")` raise
  # `QueryBuildError` on every engine. PostgreSQL used to send them, and the server rejected them with a
  # `StatementError`. A month times a float column (`Result.points`) raises `QueryBuildError` on
  # PostgreSQL, where it spread the fraction at 30 days a month, and `BackendCapabilityError` on SQLite
  # and MySQL; so does `Max` of a month product times 1.5, which PostgreSQL built until #1583. Why it matters: the error type is the contract — a `QueryBuildError` is raised by the
  # build, where the server's rejection arrived as a `StatementError` — and this checks it through a
  # real driver's connection, not a mock.
  @testset "meaningless interval arithmetic and a fraction of a month are refused at build (#1572, #1576)" begin
    for expr in (F("time") + 5, F("lap") + F("time"), F("time") * F("time"))
      q = M.Lap_times.objects
      q.filter("raceid__year" => 2009, "raceid__round" => 1, "lap" => 1)
      q.values("driverid", "x" => expr)
      err = try q |> DataFrame; nothing catch e; e end
      @test err isa PormG.QueryBuildError
    end
    q = M.Result.objects
    q.filter("raceid__year" => 2009, "raceid__round" => 1)
    q.values("driverid", "m" => F("points") * Dates.Month(1))
    err = try q |> DataFrame; nothing catch e; e end
    @test err isa (by_engine(sqlite = false, postgres = true, mysql = false) ?
                   PormG.QueryBuildError : PormG.BackendCapabilityError)
    # #1583: the month is seen through a function too. `Max` of a month product scaled by a float built on
    # PostgreSQL and spread the fraction at 30 days a month.
    q = M.Result.objects
    q.filter("raceid__year" => 2009, "raceid__round" => 1)
    q.values("x" => PormG.Functions.Max(F("grid") * Dates.Month(1)) * 1.5)
    err = try q |> DataFrame; nothing catch e; e end
    @test err isa (by_engine(sqlite = false, postgres = true, mysql = false) ?
                   PormG.QueryBuildError : PormG.BackendCapabilityError)
  end

  # #1581 — a number times a CTE duration column is the interval scaled, as it is with the model column.
  # For laps 1 to 3 of the 2009 Australian GP, each lap number times the driver's best lap of the race,
  # the best lap held in a CTE keyed on the driver beside its `milliseconds`. The oracle is the lap number
  # times that `milliseconds` minimum, in Julia; the product reads back as a `Dates.CompoundPeriod` on
  # every engine. Before, SQLite multiplied the best lap's `HH:MM:SS` text (`'00:01:28.020' * 2` is `0`)
  # and MySQL read the product's microseconds back as an integer. A float column plus the CTE duration
  # column raises `QueryBuildError` on every engine, as `F("points") + F("time")` does; it built and
  # answered on SQLite and MySQL. Why it matters: both were wrong values with no error.
  @testset "a number times a CTE duration column is the interval scaled (#1581)" begin
    best() = (b = M.Lap_times.objects;
              b.filter("raceid__year" => 2009, "raceid__round" => 1);
              b.values("driverid", "best" => PormG.Functions.Min("time"), "best_ms" => PormG.Functions.Min("milliseconds"));
              b)
    q = M.Lap_times.objects
    q.with("c" => best(), join_field = "driverid" => "driverid", join_type = "INNER")
    q.filter("raceid__year" => 2009, "raceid__round" => 1, "lap__@lte" => 3)
    q.values("driverid", "lap", "best_ms" => PormG.CTE("c", "best_ms"), "scaled" => F("lap") * PormG.CTE("c", "best"))
    q.order_by("driverid", "lap")
    df = q |> DataFrame
    @test size(df, 1) > 3
    @test all(x -> x isa Dates.CompoundPeriod, df.scaled)
    @test [Dates.toms(x) for x in df.scaled] == df.lap .* df.best_ms

    r = M.Result.objects
    r.with("c" => best(), join_field = "driverid" => "driverid", join_type = "INNER")
    r.filter("raceid__year" => 2009, "raceid__round" => 1)
    r.values("driverid", "x" => F("points") + PormG.CTE("c", "best"))
    err = try r |> DataFrame; nothing catch e; e end
    @test err isa PormG.QueryBuildError
    @test occursin("with an interval on the right of a value that is not one", sprint(showerror, err))
  end

  # #1568 — a negative interval with a fraction of a second reads back exact. The 2009 Australian GP's
  # laps 1 to 3 slower than 157 s: each lap time less twice itself is minus the lap time, a negative
  # interval with milliseconds (`-00:02:37.754`). LibPQ.jl reads PostgreSQL's ISO 8601 text and lost the
  # fraction's sign (`PT-2M-37.754S` as -156.246 s, with no error); Postgres.jl and the other engines read
  # it right. The oracle is the stored `milliseconds`, negated in Julia. Run on both PostgreSQL drivers.
  @testset "a negative interval with a fraction reads back exact, on every driver (#1568)" begin
    q = M.Lap_times.objects
    q.filter("raceid__year" => 2009, "raceid__round" => 1, "lap__@lte" => 3, "milliseconds__@gte" => 157000)
    q.values("driverid", "lap", "milliseconds", "neg" => F("time") - F("time") * 2)
    q.order_by("driverid", "lap")
    df = q |> DataFrame
    @test size(df, 1) == 3   # 157754, 158132 and 184966 ms, each a lap 1
    @test all(x -> x isa Dates.CompoundPeriod, df.neg)
    @test any(!iszero, df.milliseconds .% 1000)   # the premise: a fraction to lose the sign of
    @test [Dates.toms(x) for x in df.neg] == .-df.milliseconds
  end

  # #1301 — a `Case` whose value is a duration, in arithmetic. SQLite holds the value as its `HH:MM:SS`
  # text and multiplied that text (`'00:01:30' * 2` is `0`), with no error: it is refused there now, as
  # an interval with no millisecond form (#881). PostgreSQL computes `interval * bigint`, and the result
  # is typed an interval, so it reads back as a `Dates.CompoundPeriod`. The arithmetic inside each
  # branch, the spelling the docs give, builds on both. The oracle is the stored `milliseconds`.
  @testset "a Case over a duration in arithmetic is an interval; SQLite refuses it (#1301)" begin
    FN = PormG.Functions
    function laps(expr)
      q = M.Lap_times.objects
      q.filter("raceid__year" => 2009, "raceid__round" => 1, "lap__@lte" => 2)
      q.values("driverid", "lap", "milliseconds", "d" => expr)
      q.order_by("driverid", "lap")
      return q
    end
    over_case = FN.Case(FN.When("lap" => 1, then = F("time")), default = F("time")) * 2
    if by_engine(sqlite = true, postgres = false, mysql = false)   # MySQL computes a duration as its microseconds
      err = try laps(over_case) |> DataFrame; nothing catch e; e end
      @test err isa PormG.QueryBuildError
      @test occursin("not supported on SQLite", sprint(showerror, err))
    else
      df = laps(over_case) |> DataFrame
      @test size(df, 1) > 1
      @test all(x -> x isa Dates.CompoundPeriod, df.d)
      @test [Dates.toms(x) for x in df.d] == 2 .* df.milliseconds
    end
    in_branches = laps(FN.Case(FN.When("lap" => 1, then = F("time") * 2), default = F("time") * 2)) |> DataFrame
    @test size(in_branches, 1) > 1
    @test [Dates.toms(x) for x in in_branches.d] == 2 .* in_branches.milliseconds
    # Ordered inside a filter: PostgreSQL keeps the laps over two minutes; SQLite would compare the
    # `HH:MM:SS` text, so it refuses (#1301 review).
    over = M.Lap_times.objects
    over.filter("raceid__year" => 2009, "raceid__round" => 1, "lap__@lte" => 2,
                FN.Case(FN.When("lap" => 1, then = F("time")), default = F("time")) > Dates.Minute(2))
    over.values("milliseconds")
    if by_engine(sqlite = true, postgres = false, mysql = false)   # MySQL computes a duration as its microseconds
      err = try over |> DataFrame; nothing catch e; e end
      @test err isa PormG.QueryBuildError
      @test occursin("no millisecond form", sprint(showerror, err))
    else
      kept = (over |> DataFrame).milliseconds
      @test !isempty(kept)
      @test sort(kept) == sort(filter(>(120_000), in_branches.milliseconds))
    end
  end

  # #1307 — a `Case` whose value is a date, shifted by a whole number of days. SQLite added the number
  # to the date's `YYYY-MM-DD` text (`'2009-03-29' + 1` is `2010`), with no error, and PostgreSQL
  # rendered `date + bigint`, which it has no operator for. The `Case` is now the date side of the
  # shift, as a `DateField` column is (#568): on both engines the value is the date one day later, read
  # back as a `Date`. The oracle is each race's own date, plus one day in Julia; a minus-date gives the
  # day count back.
  @testset "a Case over dates shifted by a number is the date one day later (#1307)" begin
    FN = PormG.Functions
    date_case() = FN.Case(FN.When("round" => 1, then = F("date")), default = F("date"))
    q = M.Race.objects
    q.filter("year" => 2009)
    q.values("raceid", "date", "next" => date_case() + 1, "gap" => date_case() - F("date"))
    q.order_by("raceid")
    df = q |> DataFrame
    @test size(df, 1) > 1
    @test all(x -> x isa Dates.Date, df.next)
    @test df.next == [Dates.Date(string(d)) + Dates.Day(1) for d in df.date]
    @test all(==(0), df.gap)
  end

  # #1311 — the #1301 refusal reaches the ALIAS. A `Case` over a duration has no millisecond form on
  # SQLite, so an ordering filter or an `order_by` on its alias compared and sorted the `HH:MM:SS`
  # text, putting a driver past 100 h below one at 99 h, while the same comparison inside an expression
  # was refused. Each driver's lap time over four seasons is summed inside the `Case`, beside the summed
  # `milliseconds`, which is the oracle (#1219). On SQLite both alias spellings raise `QueryBuildError`;
  # on PostgreSQL they keep and order the drivers the milliseconds do (`HAVING CASE … END > $n`,
  # `ORDER BY "t" DESC`). Projected in a CTE, the column is read in milliseconds on SQLite (#1285:
  # `WHERE <ms of "R1_1"."t"> > ?` with `[360000000]`), so that spelling orders and filters by length on
  # both. Why it matters: the rows a filter keeps must not depend on how the comparison is spelled.
  @testset "ordering a Case duration alias is refused on SQLite; as a CTE column it orders by length (#1311)" begin
    FN = PormG.Functions
    total() = FN.Case(FN.When("driverid__@gt" => 0, then = FN.Sum("time")), default = FN.Sum("time"))
    seasons() = (b = M.Lap_times.objects;
                 b.filter("raceid__year__@range" => [2009, 2012]);
                 b.values("driverid", "t" => total(), "ms" => FN.Sum("milliseconds"));
                 b)
    totals = seasons() |> DataFrame
    hours100 = 100 * 3_600_000
    # Non-vacuous: drivers on both sides of 100 hours, so text order and numeric order disagree here.
    @test any(>(hours100), totals.ms) && any(<(hours100), totals.ms)
    by_ms(sign) = [r.driverid for r in sort(eachrow(totals); by = r -> (sign * r.ms, r.driverid))]
    over = seasons(); over.filter("t__@gt" => Dates.Hour(100))
    sorted = seasons(); sorted.order_by("-t", "driverid")
    if by_engine(sqlite = true, postgres = false, mysql = false)   # MySQL computes a duration as its microseconds
      for q in (over, sorted)
        err = try q |> DataFrame; nothing catch e; e end
        @test err isa PormG.QueryBuildError
        @test occursin("alias is not supported on SQLite", err === nothing ? "" : sprint(showerror, err))
      end
    else
      @test sort((over |> DataFrame).driverid) == sort(totals.driverid[totals.ms .> hours100])
      @test (sorted |> DataFrame).driverid == by_ms(-1)
    end
    run(build!) = (q = M.Driver.objects; q.with("c" => seasons(), join_field = "driverid" => "driverid", join_type = "INNER");
                   q.values("driverid"); build!(q); q |> DataFrame)
    @test sort(run(q -> q.filter("c__t__@gt" => Dates.Hour(100))).driverid) == sort(totals.driverid[totals.ms .> hours100])
    @test run(q -> q.order_by("-c__t", "driverid")).driverid == by_ms(-1)
  end

  # #894 — sorting and filtering an interval's VALUE on both engines. On SQLite a projected interval is
  # its `HH:MM:SS` text, which sorts `"100:00:00"` before `"99:00:00"` and `"-01:00:00"` before
  # `"-02:00:00"`; PormG orders and compares its milliseconds instead. A difference times the round
  # number spans both sides of 100 hours over the 2009 season, and its negation the negative pair.
  # The oracle is the same arithmetic in Julia over the same rows.
  @testset "an interval alias orders, filters and aggregates by its length (#894)" begin
    scaled() = (F("start_at") - F("date")) * F("round")
    negated() = (F("date") - F("start_at")) * F("round")
    base = M.Race.objects
    base.filter("year" => 2009, "start_at__@isnull" => false)
    base.values("raceid", "round", "date", "start_at")
    base.order_by("raceid")
    df = base |> DataFrame
    gap = Dict(r.raceid => r.round * Dates.value(Dates.DateTime(r.start_at) - Dates.DateTime(Dates.Date(string(r.date))))
               for r in eachrow(df))
    hours100 = 100 * 3_600_000
    # Non-vacuous: values on both sides of 100 hours, so text order and numeric order disagree here.
    @test any(>=(hours100), values(gap)) && any(<(hours100), values(gap))

    run(build!) = (q = M.Race.objects; q.filter("year" => 2009, "start_at__@isnull" => false); build!(q); q |> DataFrame)
    by_length(sign) = sort(collect(keys(gap)); by = id -> (sign * gap[id], id))

    # order_by on the alias, ties broken by raceid; the negated column sorts the negative values.
    @test run(q -> (q.values("raceid", "scaled" => scaled()); q.order_by("scaled", "raceid"))).raceid == by_length(1)
    @test run(q -> (q.values("raceid", "neg" => negated()); q.order_by("neg", "raceid"))).raceid == by_length(-1)
    @test run(q -> (q.values("raceid", "scaled" => scaled()); q.order_by("-scaled", "raceid"))).raceid ==
          sort(collect(keys(gap)); by = id -> (-gap[id], id))
    # #1313: a labelled order term of the expression itself, not projected, sorts its length too. On
    # SQLite it sorted the interval re-formatted as `HH:MM:SS` text; expected SQL there is
    # `ORDER BY <milliseconds of the expression> DESC`, on PostgreSQL the interval expression itself.
    @test run(q -> (q.values("raceid");
                    q.order_by(PormG.QueryBuilder.SQLOrder(PormG.QueryBuilder.SQLField(scaled(), "s"); orientation = "DESC"),
                               "raceid"))).raceid ==
          sort(collect(keys(gap)); by = id -> (-gap[id], id))

    # A filter on the alias: the races past 99 h, and a range across the boundary.
    @test sort(run(q -> (q.values("raceid", "scaled" => scaled()); q.filter("scaled__@gt" => Dates.Hour(99)))).raceid) ==
          sort([id for (id, g) in gap if g > 99 * 3_600_000])
    @test sort(run(q -> (q.values("raceid", "neg" => negated());
                         q.filter("neg__@range" => [-Dates.Hour(150), -Dates.Hour(50)]))).raceid) ==
          sort([id for (id, g) in gap if 50 * 3_600_000 <= g <= 150 * 3_600_000])

    # Max/Min over the interval: the longest and the shortest, read back as durations.
    ext = run(q -> q.values("year", "mx" => PormG.Functions.Max(scaled()), "mn" => PormG.Functions.Min(negated())))
    @test Dates.toms(ext[1, :mx]) == maximum(values(gap))
    @test Dates.toms(ext[1, :mn]) == -maximum(values(gap))

    # A DurationField column: lap times order and filter by their length, as Julia's milliseconds do.
    laps = M.Lap_times.objects
    laps.filter("raceid__year" => 2009, "raceid__round" => 1, "lap" => 1)
    laps.values("driverid", "milliseconds", "time")
    laps.order_by("time", "driverid")
    ldf = laps |> DataFrame
    @test size(ldf, 1) > 1
    @test ldf.milliseconds == sort(ldf.milliseconds)
    quick = M.Lap_times.objects
    quick.filter("raceid__year" => 2009, "raceid__round" => 1, "lap" => 1, "time__@lt" => Dates.Minute(2))
    quick.values("milliseconds")
    @test sort((quick |> DataFrame).milliseconds) == sort(filter(<(120_000), ldf.milliseconds))
  end

  # #1219 — a filter on a CTE column holding a duration. On SQLite the CTE body leaves its `Sum` as
  # the interval's text, and the filter compared that text with the value's, so a driver past 100 h
  # sorted below one at 99 h. Each driver's lap time over four seasons is summed in the CTE beside the
  # summed `milliseconds`, which is the oracle; the filter on the duration must pick the drivers the
  # milliseconds do, on both engines. Expected SQL, SQLite: `WHERE <ms of "R1_1"."t"> > ?` with
  # `[360000000]`; PostgreSQL: `WHERE "R1_1"."t" > $1` with `["100:00:00"]`.
  @testset "a filter on a duration CTE column compares its length (#1219)" begin
    seasons() = (b = M.Lap_times.objects;
                 b.filter("raceid__year__@range" => [2009, 2012]);
                 b.values("driverid", "t" => PormG.Functions.Sum("time"), "ms" => PormG.Functions.Sum("milliseconds"));
                 b)
    totals = seasons() |> DataFrame
    hours100 = 100 * 3_600_000
    # Non-vacuous: drivers on both sides of 100 hours, so text order and numeric order disagree here.
    @test any(>(hours100), totals.ms) && any(<(hours100), totals.ms)
    run(build!) = (q = M.Driver.objects; q.with("c" => seasons(), join_field = "driverid" => "driverid", join_type = "INNER");
                   q.values("driverid"); build!(q); sort((q |> DataFrame).driverid))
    @test run(q -> q.filter("c__t__@gt" => Dates.Hour(100))) == sort(totals.driverid[totals.ms .> hours100])
    @test run(q -> q.filter("c__t__@range" => [Dates.Hour(50), Dates.Hour(100)])) ==
          sort(totals.driverid[50 * 3_600_000 .<= totals.ms .<= hours100])
  end

  # #1285 — ordering and aggregating the same CTE column. On SQLite `order_by("c__t")` sorted the
  # text and `Max(CTE("c", "t"))` returned the text's maximum, so a driver at 99 h ranked above one past
  # 100 h. The oracle is #1219's: the summed `milliseconds` beside the summed duration. Expected SQL,
  # SQLite: `ORDER BY <ms of "R1_1"."t">` and `MAX(<ms of "R1_1"."t">)` as the interval's text;
  # PostgreSQL: `ORDER BY "R1_1"."t"` and `MAX("R1_1"."t")`, unchanged.
  @testset "ordering and aggregating a duration CTE column use its length (#1285)" begin
    seasons() = (b = M.Lap_times.objects;
                 b.filter("raceid__year__@range" => [2009, 2012]);
                 b.values("driverid", "t" => PormG.Functions.Sum("time"), "ms" => PormG.Functions.Sum("milliseconds"));
                 b)
    totals = seasons() |> DataFrame
    @test any(>(100 * 3_600_000), totals.ms) && any(<(100 * 3_600_000), totals.ms)
    by_ms(sign) = [r.driverid for r in sort(eachrow(totals); by = r -> (sign * r.ms, r.driverid))]
    run(build!) = (q = M.Driver.objects; q.with("c" => seasons(), join_field = "driverid" => "driverid", join_type = "INNER");
                   build!(q); q |> DataFrame)
    @test run(q -> (q.values("driverid"); q.order_by("c__t", "driverid"))).driverid == by_ms(1)
    @test run(q -> (q.values("driverid", "c__t"); q.order_by("-c__t", "driverid"))).driverid == by_ms(-1)
    ext = run(q -> q.values("mx" => PormG.Functions.Max(PormG.CTE("c", "t")), "mn" => PormG.Functions.Min(PormG.CTE("c", "t"))))
    @test ext[1, :mx] isa Dates.CompoundPeriod
    @test Dates.toms(ext[1, :mx]) == maximum(totals.ms)
    @test Dates.toms(ext[1, :mn]) == minimum(totals.ms)
  end

  # #1287 — a `Subquery` holding a duration, and a CTE column on the RIGHT of a comparison. On SQLite
  # both are the interval's text, so ordering by the subquery's alias, or comparing a CTE column with
  # one, compared text and put a driver past 100 h below one at 99 h. The oracle is #1219's: each
  # driver's summed `milliseconds` beside the summed duration, over 2009–2012 and over 2009–2011.
  # Expected SQL, SQLite: `ORDER BY (SELECT <ms of _pormg_v> FROM (SELECT (<subquery>) AS _pormg_v))`
  # and `<ms of "R1_1"."t"> > <ms of the subquery>` / `> <ms of "R1_2"."t">`; PostgreSQL compares and
  # orders the `interval`, unchanged.
  @testset "a duration Subquery, or a CTE column on the right, compares its length (#1287)" begin
    FN = PormG.Functions
    span(last_year) = (b = M.Lap_times.objects;
                       b.filter("raceid__year__@range" => [2009, last_year]);
                       b.values("driverid", "t" => FN.Sum("time"), "ms" => FN.Sum("milliseconds"));
                       b)
    four, three = span(2012) |> DataFrame, span(2011) |> DataFrame
    hours100 = 100 * 3_600_000
    @test any(>(hours100), four.ms) && any(<(hours100), four.ms)
    ms3 = Dict(zip(three.driverid, three.ms))
    # Non-vacuous: a driver under 100 h over three seasons and past it over four, where text order and
    # length order disagree.
    @test any(r -> get(ms3, r.driverid, 0) < hours100 < r.ms, eachrow(four))
    sub(last_year) = (s = M.Lap_times.objects;
                      s.filter("driverid" => PormG.QueryBuilder.OuterRef("driverid"), "raceid__year__@range" => [2009, last_year]);
                      s.values("t" => FN.Sum("time"));
                      PormG.QueryBuilder.Subquery(s))
    # Ordered by the subquery's alias.
    q = M.Driver.objects
    q.filter("driverid__@in" => collect(four.driverid))
    q.values("driverid", "b" => sub(2012)); q.order_by("b", "driverid")
    @test (q |> DataFrame).driverid == [r.driverid for r in sort(eachrow(four); by = r -> (r.ms, r.driverid))]
    # A CTE column compared with a `Subquery`, and with another CTE column on the right.
    want = sort([r.driverid for r in eachrow(four) if haskey(ms3, r.driverid) && r.ms > ms3[r.driverid]])
    with_four(q) = q.with("c" => span(2012), join_field = "driverid" => "driverid", join_type = "INNER")
    q = M.Driver.objects; with_four(q); q.values("driverid"); q.filter("c__t__@gt" => sub(2011))
    @test sort((q |> DataFrame).driverid) == want
    q = M.Driver.objects; with_four(q)
    q.with("d" => span(2011), join_field = "driverid" => "driverid", join_type = "INNER")
    q.values("driverid"); q.filter("c__t__@gt" => PormG.CTE("d", "t"))
    @test sort((q |> DataFrame).driverid) == want
  end

  # #900 — the functions #894 left on the text. On SQLite `Sum`/`Avg` added up the text's leading hours,
  # `Greatest`/`Least` compared the text, and `Coalesce` sorted it. The rows and the oracle are #894's;
  # a lap time's `milliseconds` column is the oracle for its `time`.
  @testset "Sum/Avg, Greatest/Least and Coalesce over intervals (#900)" begin
    FN = PormG.Functions
    scaled() = (F("start_at") - F("date")) * F("round")
    negated() = (F("date") - F("start_at")) * F("round")
    base = M.Race.objects
    base.filter("year" => 2009, "start_at__@isnull" => false)
    base.values("raceid", "round", "date", "start_at")
    df = base |> DataFrame
    gap = Dict(r.raceid => r.round * Dates.value(Dates.DateTime(r.start_at) - Dates.DateTime(Dates.Date(string(r.date))))
               for r in eachrow(df))
    @test any(>=(100 * 3_600_000), values(gap)) && any(<(100 * 3_600_000), values(gap))
    run(build!) = (q = M.Race.objects; q.filter("year" => 2009, "start_at__@isnull" => false); build!(q); q |> DataFrame)

    # Sum/Avg: the whole value, read back as a duration on both engines.
    agg = run(q -> q.values("year", "s" => FN.Sum(scaled()), "a" => FN.Avg(scaled())))
    @test agg[1, :s] isa Dates.CompoundPeriod
    @test Dates.toms(agg[1, :s]) == sum(values(gap))
    # PostgreSQL keeps microseconds, SQLite rounds the mean to the millisecond.
    @test isapprox(Dates.toms(agg[1, :a]), sum(values(gap)) / length(gap); atol = 1)

    # Greatest/Least per race, and ordered by: `scaled` is the longer, `negated` the shorter.
    gl = run(q -> (q.values("raceid", "g" => FN.Greatest(scaled(), negated()), "l" => FN.Least(scaled(), negated()));
                   q.order_by("g", "raceid")))
    @test gl.raceid == sort(collect(keys(gap)); by = id -> (gap[id], id))
    @test [Dates.toms(x) for x in gl.g] == [gap[id] for id in gl.raceid]
    @test [Dates.toms(x) for x in gl.l] == [-gap[id] for id in gl.raceid]
    # The magnitude of an interval, the spelling the guide gives for `Abs` (refused on SQLite).
    mag = run(q -> (q.values("raceid", "m" => FN.Greatest(negated(), negated() * -1)); q.order_by("raceid")))
    @test [Dates.toms(x) for x in mag.m] == [gap[id] for id in mag.raceid]

    # Coalesce: filtered by its alias, across the 100-hour boundary.
    @test sort(run(q -> (q.values("raceid", "c" => FN.Coalesce(scaled(), negated()));
                         q.filter("c__@gt" => Dates.Hour(99)))).raceid) ==
          sort([id for (id, g) in gap if g > 99 * 3_600_000])

    # A DurationField: lap times summed and averaged per driver, ordered and filtered by the sum.
    laps = M.Lap_times.objects
    laps.filter("raceid__year" => 2009, "raceid__round" => 1, "lap__@lte" => 3)
    laps.values("driverid", "milliseconds")
    ldf = laps |> DataFrame
    totals = Dict{Int,Int}()
    for r in eachrow(ldf)
      totals[r.driverid] = get(totals, r.driverid, 0) + r.milliseconds
    end
    @test length(totals) > 1
    per_driver(build!) = (q = M.Lap_times.objects; q.filter("raceid__year" => 2009, "raceid__round" => 1, "lap__@lte" => 3);
                          build!(q); q |> DataFrame)
    sums = per_driver(q -> (q.values("driverid", "total" => FN.Sum("time")); q.order_by("-total", "driverid")))
    @test sums.driverid == sort(collect(keys(totals)); by = id -> (-totals[id], id))
    @test [Dates.toms(x) for x in sums.total] == [totals[id] for id in sums.driverid]
    cut = sort(collect(values(totals)))[cld(length(totals), 2)]
    over = per_driver(q -> (q.values("driverid", "total" => FN.Sum("time")); q.filter("total__@gt" => Dates.Millisecond(cut))))
    @test sort(over.driverid) == sort([id for (id, t) in totals if t > cut])
  end

  # #907 — what #900 left on the text. On SQLite an aggregate over an interval inside arithmetic
  # computed on the text's leading hours, a duration literal among `Greatest`'s arguments kept it on
  # the text, and a `When` on an interval alias compared the text. The oracle is #900's.
  @testset "interval aggregates in arithmetic, a duration literal, a When on an alias (#907)" begin
    FN = PormG.Functions
    scaled() = (F("start_at") - F("date")) * F("round")
    base = M.Race.objects
    base.filter("year" => 2009, "start_at__@isnull" => false)
    base.values("raceid", "round", "date", "start_at")
    df = base |> DataFrame
    gap = Dict(r.raceid => r.round * Dates.value(Dates.DateTime(r.start_at) - Dates.DateTime(Dates.Date(string(r.date))))
               for r in eachrow(df))
    @test any(>(99 * 3_600_000), values(gap)) && any(<(99 * 3_600_000), values(gap))
    run(build!) = (q = M.Race.objects; q.filter("year" => 2009, "start_at__@isnull" => false); build!(q); q |> DataFrame)

    # The mean by hand, and the total less the largest: both read back as durations.
    agg = run(q -> q.values("year", "p" => FN.Sum(scaled()) / FN.Count("raceid"), "x" => FN.Sum(scaled()) - FN.Max(scaled())))
    @test agg[1, :p] isa Dates.CompoundPeriod
    # PostgreSQL keeps microseconds, SQLite rounds the quotient to the millisecond.
    @test isapprox(Dates.toms(agg[1, :p]), sum(values(gap)) / length(gap); atol = 1)
    @test Dates.toms(agg[1, :x]) == sum(values(gap)) - maximum(values(gap))

    # A duration literal: at least 99 h, filtered across the 100-hour boundary.
    floor99 = run(q -> (q.values("raceid", "g" => FN.Greatest(scaled(), Value(Dates.Hour(99))));
                        q.filter("g__@gt" => Dates.Hour(99))))
    @test sort(floor99.raceid) == sort([id for (id, g) in gap if g > 99 * 3_600_000])

    # A When on the alias flags exactly the races over 99 h.
    flags = run(q -> (q.values("raceid", "g" => scaled(),
                               "f" => FN.Case(FN.When(Q("g__@gt" => Dates.Hour(99)); then = 1); default = 0));
                      q.order_by("raceid")))
    @test flags.f == [gap[id] > 99 * 3_600_000 ? 1 : 0 for id in flags.raceid]

    # A DurationField: each driver's first three laps, less the slowest of them.
    laps = M.Lap_times.objects
    laps.filter("raceid__year" => 2009, "raceid__round" => 1, "lap__@lte" => 3)
    laps.values("driverid", "milliseconds")
    ldf = laps |> DataFrame
    expected = Dict(first(g.driverid) => sum(g.milliseconds) - maximum(g.milliseconds) for g in groupby(ldf, :driverid))
    @test length(expected) > 1
    q = M.Lap_times.objects
    q.filter("raceid__year" => 2009, "raceid__round" => 1, "lap__@lte" => 3)
    q.values("driverid", "x" => FN.Sum("time") - FN.Max("time"))
    q.order_by("x", "driverid")
    got = q |> DataFrame
    @test got.driverid == sort(collect(keys(expected)); by = id -> (expected[id], id))
    @test [Dates.toms(x) for x in got.x] == [expected[id] for id in got.driverid]
  end

  # #1316 — a duration literal projected as an alias and filtered by an ordering lookup compared two
  # texts on both engines: SQLite the `HH:MM:SS` text (`"100:00:00" > "99:00:00"` is false), PostgreSQL
  # two parameters with no type (`"5 hours" > "40 hours"` is true). Expected SQL, SQLite: `WHERE ? > ?`
  # with the two durations' milliseconds; PostgreSQL: `WHERE $2::interval > $3`. Five results are
  # filtered, so a comparison that holds keeps all five; the oracle is Julia's comparison of the two
  # durations. A `Case` over duration literals is an interval on both engines too: PostgreSQL read its
  # untyped branches back as their text (`"100 hours"`), and it reads the duration now, as SQLite does.
  @testset "a duration-literal alias compares durations, not their text (#1316)" begin
    FN = PormG.Functions
    kept(a, b) = (q = M.Result.objects;
                  q.values("resultid", "v" => Value(a));
                  q.filter("v__@gt" => b, "resultid__@lte" => 5);
                  size(q |> DataFrame, 1))
    for (a, b) in ((Dates.Hour(100), Dates.Hour(99)), (Dates.Hour(2), Dates.Hour(1)), (Dates.Hour(5), Dates.Hour(40)),
                   (Dates.Minute(90), Dates.Hour(1) + Dates.Minute(29)), (-Dates.Hour(1), -Dates.Hour(2)))
      @test kept(a, b) == (Dates.toms(a) > Dates.toms(b) ? 5 : 0)
    end
    q = M.Result.objects
    q.filter("resultid__@lte" => 2)
    q.values("resultid", "c" => FN.Case(FN.When("resultid" => 1, then = Dates.Hour(100)), default = Dates.Minute(90)))
    q.order_by("resultid")
    c = (q |> DataFrame).c
    @test all(x -> x isa Dates.CompoundPeriod, c)
    @test [Dates.toms(x) for x in c] == [360_000_000, 5_400_000]
  end

  # #1867 — an `Interval` literal (#25) is the period it wraps. Before the fix, `Value(Interval(Month(1)))` bound
  # the wrapper struct as an untyped parameter: PostgreSQL received the text `Interval(Month(1))` and the read
  # returned that `String`, on LibPQ and Postgres.jl alike; MySQL refused the struct when the statement ran; SQLite
  # refused it as a Julia object. Expected now, on every engine: each `Interval` reads back as the same Julia type
  # and value as its bare period (`Interval("01:00:00")` as `Hour(1)`, and on PostgreSQL `Interval(Month(1))` as
  # `Month(1)`: `$1::interval`, a `CompoundPeriod`); a calendar interval is refused where the bare one is, with the
  # same error; and a filter on a duration alias compares an `Interval` as it compares the period (it raised a bare
  # `MethodError`). The oracle is the bare period's own outcome on the same row, stated without an engine branch.
  @testset "an Interval literal reads back as the period it wraps (#1867)" begin
    QB = PormG.QueryBuilder
    read1(x) = (q = M.Result.objects; q.filter("resultid" => 1); q.values("x" => Value(x)); (q |> DataFrame).x[1])
    # What a read answers: its value, or the error it raises. No engine branch: the wrapper means the bare period
    # on every engine, so the two outcomes must be the same whichever engine reads a month and whichever refuses it.
    outcome(x) = try
      (:read, read1(x))
    catch e
      e isa PormG.PormGError || rethrow()
      (:refused, typeof(e), sprint(showerror, e))
    end
    same_outcome(a, b) = a[1] == b[1] && (a[1] === :read ? (typeof(a[2]) == typeof(b[2]) && isequal(a[2], b[2])) : a[2:3] == b[2:3])
    for (wrapped, bare) in ((QB.Interval("01:00:00"), Dates.Hour(1)), (QB.Interval(Dates.Month(1)), Dates.Month(1)),
                            (QB.Interval(Dates.Quarter(1)), Dates.Quarter(1)))
      w, b = outcome(wrapped), outcome(bare)
      @test same_outcome(w, b)
      # A read of an interval literal is the interval: before #1867 the wrapper read back as its printed `String`.
      w[1] === :read && bare isa Dates.Hour && @test w[2] isa Dates.CompoundPeriod
    end
    @test outcome(QB.Interval("01:00:00"))[1] === :read   # the time-only form reads on every engine
    kept(b) = (q = M.Result.objects;
               q.values("resultid", "v" => Value(Dates.Hour(100)));
               q.filter("v__@gt" => b, "resultid__@lte" => 5);
               size(q |> DataFrame, 1))
    @test kept(QB.Interval(Dates.Hour(99))) == kept(Dates.Hour(99)) == 5
    @test kept(QB.Interval(Dates.Hour(101))) == kept(Dates.Hour(101)) == 0
  end

  # #1871 — two interval-literal edges, stated without an engine branch.
  # Case 1: a `Case` declared as an interval with a `Quarter(1)` default. On PostgreSQL it bound `$n::interval` and the
  # server refused `1 quarter` as interval input when the statement ran (SQLSTATE 22007, LibPQ and Postgres.jl); SQLite
  # and MySQL refused the calendar period at build. #1871 refused it at build everywhere; since #1877 it does exactly
  # what `Month(3)` does: it runs on PostgreSQL, and SQLite and MySQL refuse it as they refuse a month.
  # Case 2: `@range` over two fixed durations of different types was refused ("requires exactly 2 values, got 2").
  # Expected now: the same rows as the pair in one unit, on every engine. The oracle is that converted pair's own rows.
  @testset "a quarter default under a declared interval does what three months do; a mixed fixed-duration range filters (#1871)" begin
    built(default) = try
      q = M.Result.objects
      q.filter("resultid" => 1)
      q.values("x" => PormG.Functions.Case(PormG.Functions.When("resultid" => -1, then = F("fastestlaptime")),
                                           default = default, output_field = PormG.Models.DurationField()))
      q |> DataFrame
      :ran
    catch e
      e isa PormG.PormGError || rethrow()
      typeof(e)
    end
    @test built(Dates.Quarter(1)) === built(Dates.Month(3))
    @test built(PormG.QueryBuilder.Interval(Dates.Quarter(1))) === built(Dates.Month(3))   # the wrapper is the period (#1867)

    ids(lo, hi) = (q = M.Result.objects;
                   q.filter("fastestlaptime__@range" => (lo, hi), "raceid__year" => 2009);
                   q.values("resultid");
                   q.order_by("resultid");
                   (q |> DataFrame).resultid)
    want = ids(Dates.Second(60), Dates.Second(120))
    @test !isempty(want)
    @test ids(Dates.Minute(1), Dates.Second(120)) == want
    @test ids(Dates.Millisecond(60_000), Dates.Minute(2)) == want
  end

  # #1877 — a `Quarter` is three months. On PostgreSQL a projected `Value(Quarter(1))` bound uncast and read back as the
  # `String` "1 quarter" (LibPQ and Postgres.jl, measured); it now binds `Month(3)` and reads back as `Value(Month(3))`
  # does. SQLite and MySQL refuse a quarter as they refuse a month. A range pair `(Quarter(1), Month(6))` on a month
  # alias keeps the rows of `(Month(3), Month(6))`. Stated without an engine branch: the oracle is the months' own
  # outcome on the same rows, the read's Julia type and value, or the refusal's type.
  @testset "a Quarter literal does what the months it is do (#1877)" begin
    read1(x) = (q = M.Result.objects; q.filter("resultid" => 1); q.values("x" => Value(x)); (q |> DataFrame).x[1])
    outcome(f) = try
      v = f(); (:read, typeof(v), v)
    catch e
      e isa PormG.PormGError || rethrow()
      (:refused, typeof(e))
    end
    for (q, m) in ((Dates.Quarter(1), Dates.Month(3)), (Dates.Quarter(1) + Dates.Day(2), Dates.Month(3) + Dates.Day(2)),
                   (PormG.QueryBuilder.Interval(Dates.Quarter(2)), Dates.Month(6)))
      a, b = outcome(() -> read1(q)), outcome(() -> read1(m))
      @test isequal(a, b)
      a[1] === :read && @test a[2] === Dates.CompoundPeriod   # never the String "1 quarter"
    end
    kept(lo, hi) = (q = M.Result.objects;
                    q.values("resultid", "v" => Value(Dates.Month(4)));
                    q.filter("v__@range" => (lo, hi), "resultid__@lte" => 5);
                    size(q |> DataFrame, 1))
    k = outcome(() -> kept(Dates.Quarter(1), Dates.Month(6)))
    @test isequal(k, outcome(() -> kept(Dates.Month(3), Dates.Month(6))))
    k[1] === :read && @test k[3] == 5   # four months lie between a quarter and six months, on every row
    @test isequal(outcome(() -> kept(Dates.Quarter(2), Dates.Month(6))), outcome(() -> kept(Dates.Month(6), Dates.Month(6))))
  end

  # #1886 — PostgreSQL keeps intervals to the microsecond and rounded a sub-microsecond part silently: in a filter on a
  # `DurationField` (the value bound as its text), in a duration string, and in date arithmetic (`make_interval(secs =>
  # 4.0e-7)`). It now refuses the inexact count with #1877's message, on every position; SQLite and MySQL keep their
  # documented rounding (#881, #900) and build. The oracles do not depend on the engine: an exact count returns the rows
  # its microseconds return; `lap > lap - 3 µs` holds for every non-NULL lap where the engine keeps microseconds.
  @testset "a sub-microsecond duration is refused on PostgreSQL, an exact one is its microseconds (#1886)" begin
    lap(f) = (q = M.Result.objects; f(q); q.count())
    outcome(f) = try
      f(); :built
    catch e
      e isa PormG.InvalidValueError || rethrow()
      occursin("not a whole number of microseconds", PormG._emsg(sprint(showerror, e); color = false)) ? :refused : e
    end
    departs = by_engine(postgres = :refused, sqlite = :built, mysql = :built)
    ns, us = Dates.Nanosecond, Dates.Microsecond
    positions = (
      () -> lap(q -> q.filter("fastestlaptime" => ns(1500))),
      () -> lap(q -> q.filter("fastestlaptime__@gt" => ns(1500))),
      () -> lap(q -> q.filter("fastestlaptime__@in" => [ns(2500)])),
      () -> lap(q -> q.filter("fastestlaptime__@range" => [ns(2001), ns(2400)])),
      () -> lap(q -> q.filter(Q("fastestlaptime__@lt" => ns(2500)))),
      () -> lap(q -> q.filter("fastestlaptime" => "00:00:00.0000015")),
      () -> lap(q -> (q.values("raceid", "m" => Max("fastestlaptime")); q.filter("m__@gt" => ns(1500)))),
      () -> lap(q -> q.filter("fastestlaptime__@gt" => F("fastestlaptime") - ns(400))),
      () -> (q = M.Race.objects; q.filter("result__fastestlaptime__@gt" => ns(1500)); q.distinct(); q.count()),
    )
    for (i, f) in enumerate(positions)
      @test (i, outcome(f)) == (i, departs)
    end
    # An exact count filters and computes as its microseconds, on every engine.
    @test lap(q -> q.filter("fastestlaptime__@gt" => ns(3000))) == lap(q -> q.filter("fastestlaptime__@gt" => us(3)))
    @test lap(q -> q.filter("fastestlaptime__@in" => [ns(83_000_000_000)])) ==
          lap(q -> q.filter("fastestlaptime__@in" => [us(83_000_000)]))
    nonnull = lap(q -> q.filter("fastestlaptime__@isnull" => false))
    @test nonnull > 0
    # Computed and read back: `lap + Nanosecond(3000)` is `lap + Microsecond(3)`, row for row.
    plus(d) = (q = M.Result.objects; q.filter("fastestlaptime__@isnull" => false, "raceid__year" => 2009);
               q.values("resultid", "v" => F("fastestlaptime") + d); q.order_by("resultid"); (q |> DataFrame).v)
    @test isequal(plus(ns(3000)), plus(us(3))) && !isempty(plus(us(3)))
    shifted = lap(q -> q.filter("fastestlaptime__@gt" => F("fastestlaptime") - ns(3000)))
    @test shifted == lap(q -> q.filter("fastestlaptime__@gt" => F("fastestlaptime") - us(3)))
    # Every non-NULL lap exceeds itself minus 3 µs where the engine keeps microseconds; SQLite counts arithmetic in
    # milliseconds and rounds 3 µs to 0 (#881), so there no lap exceeds itself.
    @test shifted == by_engine(postgres = nonnull, sqlite = 0, mysql = nonnull)
    # A write of an inexact string or of `F(…) + Nanosecond(1500)` is refused before any SQL on PostgreSQL. The filter
    # matches no row, so where it builds (SQLite, MySQL) nothing is written either.
    write(v) = try
      q = M.Result.objects; q.filter("resultid" => 0); q.update("fastestlaptime" => v); :built
    catch e
      e isa PormG.InvalidValueError || rethrow()
      occursin("not a whole number of microseconds", PormG._emsg(sprint(showerror, e); color = false)) ? :refused : e
    end
    @test write("00:00:00.0000015") == departs
    @test write(F("fastestlaptime") + ns(1500)) == departs
  end

  # #1894 — a `Value(…)` duration alias compared with a sub-microsecond string: the alias had no formatter, so the string
  # reached PostgreSQL as interval text and was rounded — `Value(Microsecond(2))` `@gt "00:00:00.0000015"` returned no
  # row where every row qualifies (measured with LibPQ and Postgres.jl). PostgreSQL now refuses it with #1877's message,
  # alone and through `Q`, and an exact string filters as its microseconds. SQLite and MySQL keep their own duration
  # paths (#881), checked in test/unit/test_pg_submicrosecond_1886.jl. The oracle is the row count: 2 µs exceeds 1 µs on
  # every row and 3 µs on none.
  @testset "a Value duration alias refuses a sub-microsecond string on PostgreSQL (#1894)" begin
    if only_on(:postgres, "the PostgreSQL duration check (#1886); SQLite and MySQL keep their own duration paths (#881)")
      total = M.Result.objects.count()
      valias(f) = (q = M.Result.objects; q.values("resultid", "d" => Value(Dates.Microsecond(2))); f(q); length(q.list()))
      outcome(f) = try
        f(); :built
      catch e
        e isa PormG.InvalidValueError || rethrow()
        occursin("not a whole number of microseconds", PormG._emsg(sprint(showerror, e); color = false)) ? :refused : e
      end
      @test outcome(() -> valias(q -> q.filter("d__@gt" => "00:00:00.0000015"))) == :refused
      @test outcome(() -> valias(q -> q.filter(Q("d__@lt" => "00:00:00.0000025")))) == :refused
      @test valias(q -> q.filter("d__@gt" => "00:00:00.000001")) == total
      @test valias(q -> q.filter("d__@gt" => "00:00:00.000001000")) == total
      @test valias(q -> q.filter("d__@gt" => "00:00:00.000003000")) == 0
      @test valias(q -> q.filter(Q("d__@lt" => Dates.Nanosecond(3000)))) == total
    end
  end

  # #882 — an IntegerField beside a date is a whole number of days on both engines. SQLite used to
  # subtract it from the YEAR. The oracle is the same shift in Julia over the same rows.
  @testset "an integer column shifts a date by whole days (#882)" begin
    # The field-expressions guide's example: each 2009 race date moved back by its round number.
    query = M.Race.objects
    query.filter("year" => 2009, "start_at__@isnull" => false)
    query.values("raceid", "round", "date", "start_at",
                 "shifted" => F("date") - F("round"),
                 "count_first" => F("round") + F("date"),
                 "start_shifted" => F("start_at") + F("round"))
    query.order_by("raceid")
    df = query |> DataFrame
    @test size(df, 1) > 1
    dates = Dates.Date.(string.(df.date))
    @test Dates.Date.(string.(df.shifted)) == [d - Dates.Day(r) for (d, r) in zip(dates, df.round)]
    @test Dates.Date.(string.(df.count_first)) == [d + Dates.Day(r) for (d, r) in zip(dates, df.round)]
    @test [Dates.DateTime(x) for x in df.start_shifted] ==
          [Dates.DateTime(s) + Dates.Day(r) for (s, r) in zip(df.start_at, df.round)]
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# #895: a function on the left of a comparison filters rows; an aggregate there is refused.
# The aggregate spelling rendered `WHERE (MAX(…) - MIN(…)) > ?`, which both engines reject at the
# driver; it now raises before anything is sent. The guide's two examples, with oracles computed in
# Julia over the same rows: the drivers whose surname lowercases to "senna", and the races whose lap
# spread is over an hour through the alias spelling the refusal points at.
# ─────────────────────────────────────────────────────────────────────────────
@testset "A function comparison filters rows; an aggregate one is refused (#895)" begin
  FN = PormG.Functions
  query = M.Driver.objects
  query.filter(FN.Lower("surname") == "senna")
  query.values("forename", "surname")
  df = query |> DataFrame
  everyone = M.Driver.objects.values("forename", "surname") |> DataFrame
  expected = sort(everyone[lowercase.(everyone.surname) .== "senna", :forename])
  @test length(expected) == 2
  @test sort(df.forename) == expected

  refused = M.Lap_times.objects
  refused.values("raceid")
  refused.filter((FN.Max("milliseconds") - FN.Min("milliseconds")) > 3_600_000)
  @test_throws PormG.QueryBuildError refused |> DataFrame

  query = M.Lap_times.objects
  query.values("raceid", "spread" => FN.Max("milliseconds") - FN.Min("milliseconds"))
  query.filter("spread__@gt" => 3_600_000)
  query.order_by("raceid")
  df = query |> DataFrame
  laps = M.Lap_times.objects.values("raceid", "milliseconds") |> DataFrame
  spread = combine(groupby(laps, :raceid), :milliseconds => (x -> maximum(x) - minimum(x)) => :spread)
  @test !isempty(df.raceid)
  @test df.raceid == sort(spread[spread.spread .> 3_600_000, :raceid])
end

# ─────────────────────────────────────────────────────────────────────────────
# A boolean function as a When condition returns rows; a non-boolean one is refused (#942)
# `When(Cast("laps", "boolean"))` is a condition on both engines (non-zero laps reads true), so it must
# keep returning the same rows PostgreSQL and SQLite agree on. `When(Lower("driverid__surname"))` is
# not: PostgreSQL rejected it and SQLite took the default on every row, so PormG refuses it before
# anything is sent — and the comparison the refusal suggests returns exactly the rows Julia finds.
# ─────────────────────────────────────────────────────────────────────────────
@testset "A boolean function is a When condition; a non-boolean one is refused (#942)" begin
  FN = PormG.Functions
  query = M.Result.objects
  query.filter("raceid__year" => 2009)
  query.values("resultid", "laps",
               "started" => FN.Case([FN.When(FN.Cast("laps", "boolean"), then = 1)], default = 0))
  df = query |> DataFrame
  @test nrow(df) > 0
  @test df.started == Int.(df.laps .> 0)
  @test 0 < sum(df.started) < nrow(df)            # both branches are taken in 2009

  @test_throws PormG.QueryBuildError FN.When(FN.Lower("driverid__surname"), then = 1)
  # The render-time half: a `Coalesce` over two joined text columns is typed once they resolve.
  refused = M.Result.objects
  refused.values("c" => FN.Case([FN.When(FN.Coalesce("driverid__surname", "driverid__forename"), then = 1)], default = 0))
  @test_throws PormG.QueryBuildError refused |> DataFrame

  query = M.Result.objects
  query.filter("raceid__year" => 2009)
  query.values("driverid__surname",
               "button" => FN.Case([FN.When(FN.Lower("driverid__surname") == "button", then = 1)], default = 0))
  df = query |> DataFrame
  @test sum(df.button) == count(==("Button"), df.driverid__surname) > 0
end
