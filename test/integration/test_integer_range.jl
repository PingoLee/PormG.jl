# =============================================================================
# An integer outside its field's range is never sent to the database
#
# CONTRACT being tested: `race.round` is an IntegerField, 32 bits. Every writer refuses a wider integer before any SQL, on
# each engine, and the row keeps what it held. A filter is not checked: it answers what the engine answers.
#
# Isolation: races 920061-920069 of the F1 table, deleted before and after.
#
# julia -t auto --project=test/integration test/integration/test_integer_range.jl
# PORMG_POSTGRES_DRIVER=Postgres julia -t auto --project=test/integration test/integration/test_integer_range.jl
# PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_integer_range.jl
# PORMG_DB=db_my julia -t auto --project=test/integration test/integration/test_integer_range.jl
# =============================================================================

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using Dates

@testset "an integer outside its field's range on $(adapter_name)" begin
  row(id, round) = Dict{String, Any}("raceid" => id, "year" => 2009, "round" => round, "circuitid" => 1, "name" => "Integer range",
                                     "date" => Date(2009, 3, 29), "url" => "https://example.com/range")
  scope() = M.Race.objects.filter("raceid__@range" => (920_061, 920_069))
  stored() = M.Race.objects.filter("raceid" => 920_061).values("round").get()[:round]
  refusal(f) = try f(); nothing catch e; e end
  scope().delete()
  try
    M.Race.objects.create(row(920_061, 2147483647)...)
    @test stored() == 2147483647

    # What: each writer with 2^31. Expected SQL: none. Why: SQLite stored it; PostgreSQL and MySQL raised a
    # `StatementError` once the statement ran.
    wide = 2147483648
    rest = Dict{String, Any}(k => v for (k, v) in row(920_062, wide) if k != "raceid")
    writers = Dict{Symbol, Function}(
      :create => () -> M.Race.objects.create(row(920_062, wide)...),
      :update_or_create => () -> M.Race.objects.update_or_create("raceid" => 920_062; defaults = rest),
      :get_or_create => () -> M.Race.objects.get_or_create("raceid" => 920_062; defaults = rest),
      :get_or_create_lookup => () -> M.Race.objects.get_or_create("raceid" => 920_061, "round" => wide; defaults = filter(p -> first(p) != "round", rest)),
      :update => () -> M.Race.objects.filter("raceid" => 920_061).update("round" => wide),
      :save => () -> (r = M.Race.objects.filter("raceid" => 920_061).get(); r.round = wide; r.save()),
      :bulk_insert => () -> PormG.bulk_insert(M.Race.objects, DataFrame([row(920_062, 1), row(920_063, wide)])),
      :bulk_update => () -> PormG.bulk_update(M.Race.objects, DataFrame(raceid = [920_061], round = [wide]);
                                              columns = ["round"], match_on = ["raceid"]))
    PormG.Kernel._supports(PormG.config[PORMG_DB_FOLDER].connections, :copy) && (writers[:bulk_copy] = () -> PormG.bulk_copy(M.Race.objects, DataFrame([row(920_062, 1), row(920_063, wide)])))
    for (name, write) in writers
      e = refusal(write)
      @test (name, e isa PormG.InvalidValueError && e.kind === :range) == (name, true)
      @test (name, scope().count(), stored()) == (name, 1, 2147483647)
    end

    # What: a filter with a value the column cannot hold. Expected SQL: `WHERE "round" = $1` with 2^31 bound.
    # Expected: no row on SQLite and MySQL; PostgreSQL types the parameter as the column's `integer` and refuses it.
    # Why: the range is the writers' check, and docs/src/fields.md says what a filter does on each engine.
    beyond = () -> scope().filter("round" => wide).count()
    if by_engine(postgres = true, sqlite = false, mysql = false)
      @test refusal(beyond) isa PormG.StatementError
    else
      @test beyond() == 0
    end
  finally
    scope().delete()
  end
end

# What: each writer into the two positive fields with a value that is no integer, on a scratch table, then with integers in the
#   other types a caller has (text, `Decimal`).
# Expected: `InvalidValueError`, kind `:type`, no SQL, and the row as it was; the integers stored as they are. A negative one
#   is `:range`.
# Why: the fields checked the range alone. SQLite stored 12.5 in an integer column, MySQL stored 13, and PostgreSQL raised a
#   `StatementError`.
@testset "the positive integer fields take integers only on $(adapter_name)" begin
  stint = Models.Model("integer_range_stint", id = Models.IDField(), grid = Models.PositiveSmallIntegerField(null = true),
                       laps = Models.PositiveIntegerField(null = true))
  stint.connect_key = PORMG_DB_FOLDER
  drop() = PormG.fetch(PormG.config[PORMG_DB_FOLDER], "DROP TABLE IF EXISTS integer_range_stint")
  drop()
  try
    @test PormG.Migrations.ensure_table!(stint, PORMG_DB_FOLDER; force = true) === :created
    stint.objects.create("id" => 1, "grid" => 3, "laps" => 58)
    one(field) = stint.objects.filter("id" => 1).values(field).get()[Symbol(field)]
    kind(f) = try f(); :written catch e; e isa PormG.InvalidValueError ? e.kind : typeof(e) end
    for field in ("grid", "laps")
      held = one(field)
      writers = Dict{Symbol, Function}(
        :create => x -> stint.objects.create("id" => 2, field => x),
        :update => x -> stint.objects.filter("id" => 1).update(field => x),
        :save => x -> (r = stint.objects.filter("id" => 1).get(); setproperty!(r, Symbol(field), x); r.save()),
        :get_or_create => x -> stint.objects.get_or_create("id" => 2; defaults = Dict{String, Any}(field => x)),
        :update_or_create => x -> stint.objects.update_or_create("id" => 1; defaults = Dict{String, Any}(field => x)),
        :bulk_insert => x -> PormG.bulk_insert(stint.objects, DataFrame("id" => [2], field => [x])),
        :bulk_update => x -> PormG.bulk_update(stint.objects, DataFrame("id" => [1], field => [x]); columns = [field], match_on = ["id"]))
      PormG.Kernel._supports(PormG.config[PORMG_DB_FOLDER].connections, :copy) &&
        (writers[:bulk_copy] = x -> PormG.bulk_copy(stint.objects, DataFrame("id" => [2], field => [x])))
      for (name, write) in writers, (x, want) in ((true, :type), (12.0, :type), (12.5, :type), ("1e3", :type),
                                                  (parse(PormG.Decimals.Decimal, "2.5"), :type), (Date(2009, 3, 29), :type), (-1, :range))
        @test (name, field, x, kind(() -> write(x))) == (name, field, x, want)
      end
      @test stint.objects.count() == 1 && one(field) == held
      for (x, stored) in (("12", 12), (PormG.Decimals.Decimal(13), 13), (Int32(14), 14))
        writers[:update](x)
        @test one(field) == stored
        writers[:bulk_update](x)
        @test one(field) == stored
      end
    end
  finally
    drop()
  end
end
