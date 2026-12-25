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
