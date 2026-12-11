# ============================================================
# test/unit/test_bulk_returning_typed_1836.jl
#
# bulk_insert(…; returning = T): the written rows built into a struct or NamedTuple type the caller declares
# (#1836), by the typed read's rules (#1352).
#
# CONTRACT being tested:
#   - The fields are `fieldnames(T)`, validated as `returning = [names]` validates them: the same
#     `UnknownFieldError`, in the same order, before any SQL.
#   - The executed call returns `(count::Int, rows::Vector{T})`, and a caller that names `T` infers that type.
#   - Each cell takes T's field type by the typed read's cell rules: an integer width converts (range-checked),
#     NULL reads as the declared `nothing`/`missing`, and anything else must already be the field's type.
#   - The type decides a row the call did not write (the maintainer's decision on #1836): `returning = T`
#     refuses, before any write, `on_conflict` DO NOTHING and a NULL key cell; `returning = Union{Missing, T}`
#     returns `missing` for each such row, as the name list does.
#   - Everything else is the name list's: the same SQL and parameters, and the refusals the two forms share with the
#     same text, in the same order (the typed refusals come after the table is read and before the cells are
#     validated). A cell `T` refuses rolls the write back. The name-list form itself is unchanged (test_bulk_returning.jl).
#
# Hermetic: a temp SQLite database for the read-back half (as test_bulk_returning.jl), and a scripted
# PostgreSQL mock for RETURNING, whose rows arrive shuffled and with PostgreSQL's `Int32` integers.
# ============================================================
# julia --project=test/integration test/unit/test_bulk_returning_typed_1836.jl

using Test
using DataFrames
using PormG
using PormG.Models: Model, CharField, IDField, IntegerField
using PormG.QueryBuilder: bulk_insert
import PormG: QueryBuildError, InvalidValueError, UnknownFieldError
import PormG.ConnectionPool: fetch, SQLiteConnectionPool
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# The 1988 results the tests write: a driver, the year, the points, and a grid slot some rows lack.
struct BR1836Row
  id::Int64
  driver::String
  points::Int64
  status::String
end
const BR1836Named = NamedTuple{(:id, :points, :grid), Tuple{Int32, Int64, Union{Nothing, Int64}}}
struct BR1836Typo          # `pointz` is no field of the model
  id::Int64
  pointz::Int64
end
struct BR1836Abstract      # an abstract field type
  id::Integer
end
struct BR1836Text          # `points` is an integer column, not text
  id::Int64
  points::String
end
struct BR1836Grid          # `grid` is NULL on some rows, and this field admits no NULL
  id::Int64
  grid::Int64
end

# Run `f(pool, model)` against a fresh temp SQLite database: `id` AUTOINCREMENT as PormG's DDL makes it, a UNIQUE
# (driver, year) to conflict on without the pk, a database default (`status`) the frame never supplies, and a
# nullable `grid`.
function br1836_with_sqlite(f)
  mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "br1836.sqlite"); pool_size = 1)
    key = "br1836_sqlite"
    PormG.config[key] = PormG.Configuration.Settings(connections = pool, db_def_folder = dir, change_data = true)
    try
      fetch(pool, """CREATE TABLE br1836_result (
        id INTEGER PRIMARY KEY AUTOINCREMENT, driver TEXT NOT NULL, year INTEGER NOT NULL,
        points INTEGER NOT NULL, grid INTEGER NULL,
        status TEXT NOT NULL DEFAULT (lower('CLASSIFIED')), UNIQUE (driver, year));""")
      model = Model("br1836_result",
        id = IDField(), driver = CharField(), year = IntegerField(), points = IntegerField(),
        grid = IntegerField(null = true),
        status = CharField(db_default = (postgres = "lower('CLASSIFIED')", sqlite = "lower('CLASSIFIED')")))
      model.connect_key = key
      f(pool, model)
    finally
      delete!(PormG.config, key)
      PormG.ConnectionPool.close_pool!(pool)   # release the handle so mktempdir can delete the file on Windows
    end
  end
end

br1836_season() = DataFrame(
  driver = ["Senna", "Prost", "Berger", "Alboreto", "Piquet"],
  year   = fill(1988, 5),
  points = [9, 6, 4, 3, 2],
  grid   = Union{Missing, Int64}[1, 2, missing, 4, missing])

br1836_count(pool) = (fetch(pool, "SELECT COUNT(*) AS n FROM br1836_result;") |> DataFrame).n[1]
br1836_ids(pool) = Dict(r.driver => r.id for r in eachrow(fetch(pool, "SELECT id, driver FROM br1836_result;") |> DataFrame))

# The exception a call raises, or `nothing`.
br1836_error(f) = try f(); nothing catch e; e end

@testset "bulk_insert returning = T (#1836), SQLite" begin

  # ─────────────────────────────────────────────────────────────────────────────
  # A struct T over an allocated pk, three chunks. Expected: `rows::Vector{BR1836Row}`, one per input row, each id
  # the one the database holds for that driver, `status` the column default the frame never supplied, and the
  # values equal to what `returning = [names]` returns for the same call on a fresh table.
  # Why: the allocated-key path is what #1835 left untrimmed, and the typed form must agree with the name list.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "struct T, allocated pk across chunks, the name list's values" begin
    typed = br1836_with_sqlite() do pool, model
      r = bulk_insert(model.objects, br1836_season(); returning = BR1836Row, chunk_size = 2)
      @test r isa NamedTuple{(:count, :rows), Tuple{Int, Vector{BR1836Row}}}
      @test r.count == 5
      ids = br1836_ids(pool)
      @test [row.id for row in r.rows] == [ids[d] for d in br1836_season().driver]
      @test [row.driver for row in r.rows] == br1836_season().driver
      @test all(row -> row.status == "classified", r.rows)
      r.rows
    end
    names = br1836_with_sqlite() do pool, model
      bulk_insert(model.objects, br1836_season(); returning = ["id", "driver", "points", "status"], chunk_size = 2).rows
    end
    @test [(row.id, row.driver, row.points, row.status) for row in typed] ==
          collect(zip(names.id, names.driver, names.points, names.status))
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # A NamedTuple T: `id::Int32` takes SQLite's `Int64` (an integer width, range-checked), and `grid::Union{Nothing,
  # Int64}` reads NULL as `nothing`. Expected: the declared types, with `nothing` where the frame had `missing`.
  # Why: the typed read's two rules a bulk insert meets most, a narrower integer and a nullable column.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "NamedTuple T: an integer width and a nullable column" begin
    br1836_with_sqlite() do pool, model
      r = bulk_insert(model.objects, br1836_season(); returning = BR1836Named)
      @test r.rows isa Vector{BR1836Named}
      @test [row.points for row in r.rows] == [9, 6, 4, 3, 2]
      @test isequal([row.grid for row in r.rows], [1, 2, nothing, 4, nothing])
      @test all(row -> row.id isa Int32, r.rows)
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # `on_conflict = (action = :update, …)` with `returning = T`: every input row is written, so T is enough.
  # Expected: Senna's existing row comes back with the points the upsert wrote and its old id; Mansell is new.
  # Why: DO UPDATE leaves no row unwritten, so the type's refusal must not fire on it.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "DO UPDATE with T returns every row" begin
    br1836_with_sqlite() do pool, model
      bulk_insert(model.objects, br1836_season()[1:1, :])
      senna = br1836_ids(pool)["Senna"]
      df = DataFrame(driver = ["Senna", "Mansell"], year = [1988, 1988], points = [10, 1], grid = [1, 9])
      r = bulk_insert(model.objects, df; returning = BR1836Row,
        on_conflict = (action = :update, target = ["driver", "year"], set = ["points"]))
      @test [row.points for row in r.rows] == [10, 1]
      @test r.rows[1].id == senna
      @test r.rows[2].id == br1836_ids(pool)["Mansell"]
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # DO NOTHING with `returning = Union{Missing, T}`: the skipped row is `missing`, the rest are T. Expected: the
  # same rows, `missing` included, as the name list's for the same call (Prost already in the table is skipped).
  # Why: the maintainer's decision — the declared type admits a skipped row, so the call is allowed.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "DO NOTHING with Union{Missing, T}" begin
    for (typed, label) in ((true, "typed"), (false, "names"))
      br1836_with_sqlite() do pool, model
        bulk_insert(model.objects, br1836_season()[2:2, :])
        conflict = (action = :nothing, target = ["driver", "year"])
        if typed
          r = bulk_insert(model.objects, br1836_season()[1:3, :]; returning = Union{Missing, BR1836Row},
                          on_conflict = conflict)
          @test r.rows isa Vector{Union{Missing, BR1836Row}}
          @test r.count == 2
          @test ismissing(r.rows[2])
          @test [r.rows[1].driver, r.rows[3].driver] == ["Senna", "Berger"]
        else
          r = bulk_insert(model.objects, br1836_season()[1:3, :]; returning = ["id"], on_conflict = conflict)
          @test isequal(ismissing.(r.rows.id), [false, true, false])
        end
      end
    end
    # A key repeated inside the table under DO NOTHING is written once, by its first occurrence; the later one is
    # `missing` (the name list's `first_only` rule), and an empty table gives `Union{Missing, T}[]`.
    br1836_with_sqlite() do pool, model
      df = DataFrame(driver = ["Senna", "Senna", "Prost"], year = fill(1988, 3), points = [9, 1, 6],
                     grid = Union{Missing, Int64}[1, 2, 3])
      r = bulk_insert(model.objects, df; returning = Union{Missing, BR1836Row},
                      on_conflict = (action = :nothing, target = ["driver", "year"]))
      @test r.count == 2
      @test r.rows[1].points == 9 && ismissing(r.rows[2]) && r.rows[3].driver == "Prost"
      e = @test_logs (:warn,) bulk_insert(model.objects, df[1:0, :]; returning = Union{Missing, BR1836Row})
      @test e.rows isa Vector{Union{Missing, BR1836Row}} && isempty(e.rows)
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # The type decides a row the call cannot write or match, before any write. Expected: `returning = T` with DO
  # NOTHING (either spelling, on any table, the empty one included) raises QueryBuildError naming
  # `Union{Missing, T}`; a NULL key cell raises the same, naming the row and the key field; nothing is written.
  # With `Union{Missing, T}` the NULL-key row is written and `missing`.
  # Why: a `Vector{T}` has no place for such a row, and a refusal that depends on the data would pass in a test
  # and fail in production.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "T refuses DO NOTHING and a NULL key before any write" begin
    br1836_with_sqlite() do pool, model
      for conflict in (:nothing, (action = :nothing, target = ["driver", "year"]))
        for df in (br1836_season(), br1836_season()[1:0, :])
          e = br1836_error(() -> bulk_insert(model.objects, df; returning = BR1836Row, on_conflict = conflict))
          @test e isa QueryBuildError
          @test occursin("on_conflict DO NOTHING can skip a row", e.msg)
          @test occursin("Union{Missing, $(BR1836Row)}", e.msg)
        end
      end
      @test br1836_count(pool) == 0
      # A NULL in the `on_conflict` target, under DO UPDATE: written, but its row cannot be looked up. `code` is a
      # nullable UNIQUE column, as in test_bulk_returning.jl's NULL-key case.
      fetch(pool, "CREATE TABLE br1836_car (id INTEGER PRIMARY KEY AUTOINCREMENT, code TEXT UNIQUE, n INTEGER NOT NULL);")
      car = Model("br1836_car", id = IDField(), code = CharField(null = true), n = IntegerField())
      car.connect_key = "br1836_sqlite"
      CarRow = @NamedTuple{code::Union{Nothing, String}, n::Int64}
      df = DataFrame(code = Union{String, Missing}["MP4/4", missing], n = [1, 2])
      conflict = (action = :update, target = ["code"], set = ["n"])
      e = br1836_error(() -> bulk_insert(car.objects, df; returning = CarRow, on_conflict = conflict))
      @test e isa QueryBuildError
      @test occursin("row 2 has no value for code", e.msg)
      @test occursin("Union{Missing, $(CarRow)}", e.msg)
      @test (fetch(pool, "SELECT COUNT(*) AS n FROM br1836_car;") |> DataFrame).n[1] == 0
      # Declared `Union{Missing, T}`, the same call writes both rows and the unmatched one is `missing`.
      r = bulk_insert(car.objects, df; returning = Union{Missing, CarRow}, on_conflict = conflict)
      @test r.count == 2
      @test r.rows[1] == (code = "MP4/4", n = 1)
      @test ismissing(r.rows[2])
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Refusals of T itself, and of a cell. Expected: an unknown field raises the UnknownFieldError the name list
  # raises, with the same text; an abstract field, a PormGRow, a Dict and `Missing` alone raise QueryBuildError
  # before any write; an integer column into a `String` field and a NULL into an `Int64` field raise the typed
  # read's InvalidValueError, naming bulk_insert, the field and its declared type.
  # Why: the typed read's rules, applied by one code path, so the two forms cannot drift.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "refusals of T and of a cell" begin
    br1836_with_sqlite() do pool, model
      typo = br1836_error(() -> bulk_insert(model.objects, br1836_season(); returning = BR1836Typo))
      named = br1836_error(() -> bulk_insert(model.objects, br1836_season(); returning = ["id", "pointz"]))
      @test typo isa UnknownFieldError && named isa UnknownFieldError
      @test sprint(showerror, typo) == sprint(showerror, named)
      for (T, text) in ((BR1836Abstract, "concrete type for every field"), (PormG.PormGRow, "PormGRow is not one"),
                        (Dict{String, Any}, "not a dictionary type"), (Missing, "names no row type"))
        e = br1836_error(() -> bulk_insert(model.objects, br1836_season(); returning = T))
        @test e isa QueryBuildError && occursin(text, e.msg)
      end
      @test br1836_count(pool) == 0
    end
    br1836_with_sqlite() do pool, model
      e = br1836_error(() -> bulk_insert(model.objects, br1836_season(); returning = BR1836Text))
      @test e isa InvalidValueError
      @test occursin("which the field's type does not take", e.msg)
      @test e.op == "bulk_insert" && e.field == "points" && e.field_type == "String"
      # The rows are built into T inside the write's transaction, so the refusal rolled the write back.
      @test br1836_count(pool) == 0
    end
    br1836_with_sqlite() do pool, model
      e = br1836_error(() -> bulk_insert(model.objects, br1836_season(); returning = BR1836Grid))
      @test e isa InvalidValueError
      @test occursin("the column is NULL", e.msg)
      @test e.field == "grid" && e.row == 3
      @test br1836_count(pool) == 0
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # The equivalence with the name list (issue acceptance): the same statement and parameters under every dry run,
  # and the same shared refusals with the same text and order. Expected: identical renders for T and for
  # `fieldnames(T)` as names; a target the INSERT does not carry, a key PormG cannot pre-allocate, and an invalid
  # on_conflict raise the same exception and text for both forms.
  # Why: the typed form must be the name list plus types, never a second pipeline that can drift.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "equivalence with the name list" begin
    br1836_with_sqlite() do pool, model
      names = [String(n) for n in fieldnames(BR1836Row)]
      for mode in (:sql, :params, :dict)
        # `isequal`: the parameters carry the frame's `missing` grid cells.
        @test isequal(bulk_insert(model.objects, br1836_season(); returning = BR1836Row, show_query = mode),
                      bulk_insert(model.objects, br1836_season(); returning = names, show_query = mode))
      end
      for kw in ((columns = ["driver", "points"], on_conflict = (action = :update, target = ["driver", "year"], set = ["points"])),
                 (on_conflict = (action = :bogus,),),
                 (on_conflict = (action = :update, target = ["driver", "year"]),))
        a = br1836_error(() -> bulk_insert(model.objects, br1836_season(); returning = BR1836Row, kw...))
        b = br1836_error(() -> bulk_insert(model.objects, br1836_season(); returning = names, kw...))
        @test a isa QueryBuildError && typeof(a) == typeof(b)
        @test a.msg == b.msg
      end
      fetch(pool, "CREATE TABLE br1836_circuit (ref TEXT PRIMARY KEY DEFAULT (hex(randomblob(8))), name TEXT NOT NULL);")
      circuit = Model("br1836_circuit", ref = CharField(primary_key = true), name = CharField())
      circuit.connect_key = "br1836_sqlite"
      a = br1836_error(() -> bulk_insert(circuit.objects, DataFrame(name = ["Monza"]); returning = @NamedTuple{ref::String}))
      b = br1836_error(() -> bulk_insert(circuit.objects, DataFrame(name = ["Monza"]); returning = ["ref"]))
      @test a isa QueryBuildError && a.msg == b.msg
      @test br1836_count(pool) == 0
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Inference (issue acceptance). `Test.@inferred bulk_insert(q, rows; returning = T)` cannot pass for any keyword
  # whose value is a type: it infers from `typeof(kwargs)`, which holds `T` as a bare `DataType`. A caller names
  # `T` in its code, so the test is a caller: a zero-argument closure. Expected: `(count::Int, rows::Vector{T})`
  # for T and `Vector{Union{Missing, T}}` for `Union{Missing, T}`, and an empty table gives `T[]`.
  # Why: the code after the call is type-stable only if this infers.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "the typed call infers" begin
    br1836_with_sqlite() do pool, model
      q = model.objects
      rows = [(driver = "Senna", year = 1988, points = 9), (driver = "Prost", year = 1988, points = 6)]
      r = @inferred (() -> bulk_insert(q, rows; returning = BR1836Row))()
      @test r isa NamedTuple{(:count, :rows), Tuple{Int, Vector{BR1836Row}}}
      more = [(driver = "Berger", year = 1988, points = 4)]
      r = @inferred (() -> bulk_insert(q, more; returning = Union{Missing, BR1836Named},
                                       on_conflict = (action = :nothing, target = ["driver", "year"])))()
      @test r.rows isa Vector{Union{Missing, BR1836Named}}
      empty = NamedTuple{(:driver, :year, :points), Tuple{String, Int, Int}}[]
      r = @test_logs (:warn,) bulk_insert(q, empty; returning = BR1836Row)
      @test r == (count = 0, rows = BR1836Row[])
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL mock: RETURNING rows scripted per INSERT, in an order no positional match survives, with integers
# as PostgreSQL's `integer` reads them (`Int32`).
# ─────────────────────────────────────────────────────────────────────────────
struct BR1836MockPg <: PormG.PormGPostgres end
PormG.config["br1836_pg"] = PormG.Configuration.Settings(connections = BR1836MockPg(), change_data = true)
const BR1836_RETURNED = DataFrame[]
const BR1836_RESERVED = Int[]

const BR1836_STATEMENTS = String[]   # every statement the mock was handed, in turn
function fetch(connection::BR1836MockPg, sql::String; conn = nothing, params = nothing, ignore_tx::Bool = false)
  push!(BR1836_STATEMENTS, sql)
  occursin("nextval(", sql) && return DataFrame(reserved_id = copy(BR1836_RESERVED))
  occursin(r"^\s*INSERT"i, sql) && return popfirst!(BR1836_RETURNED)
  return DataFrame()
end

BR1836_PG_RESULT::PormG.Models.ModelType = Model("br1836_pg_result",
  id = IDField(), driver = CharField(), points = IntegerField(), grid = IntegerField(null = true))
BR1836_PG_RESULT.connect_key = "br1836_pg"
BR1836_PG_CAR::PormG.Models.ModelType = Model("br1836_pg_car",
  id = IDField(), code = CharField(null = true), n = IntegerField())
BR1836_PG_CAR.connect_key = "br1836_pg"

function br1836_pg(f; returned, reserved = Int[])
  empty!(BR1836_RETURNED); empty!(BR1836_RESERVED); empty!(BR1836_STATEMENTS)
  append!(BR1836_RETURNED, returned); append!(BR1836_RESERVED, reserved)
  PormG.Configuration.with_tx_context(f, PormG.config["br1836_pg"].connections, :mock_tx_conn)
end

@testset "bulk_insert returning = T (#1836), PostgreSQL" begin
  # ─────────────────────────────────────────────────────────────────────────────
  # Allocated ids 101–103, each chunk's RETURNING reversed, `points` and `grid` as `Int32` and one NULL grid.
  # Expected: rows in input order; `points::Int64` widened from `Int32`; `grid` NULL → `nothing`; `id::Int32` kept.
  # Why: PostgreSQL's integer reads as `Int32`, which is why the typed read has its integer rule.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "matched by key, Int32 cells widened" begin
    df = DataFrame(driver = ["Senna", "Prost", "Berger"], points = [9, 6, 4], grid = Union{Missing, Int}[1, missing, 3])
    r = br1836_pg(reserved = [101, 102, 103], returned = [
        DataFrame(id = Int32[102, 101], points = Int32[6, 9], grid = Union{Missing, Int32}[missing, 1]),
        DataFrame(id = Int32[103], points = Int32[4], grid = Union{Missing, Int32}[3])]) do
      bulk_insert(BR1836_PG_RESULT.objects, df; returning = BR1836Named, chunk_size = 2)
    end
    @test r.count == 3
    @test r.rows isa Vector{BR1836Named}
    @test [row.id for row in r.rows] == Int32[101, 102, 103]
    @test [row.points for row in r.rows] == [9, 6, 4]
    @test isequal([row.grid for row in r.rows], [1, nothing, 3])
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # The statement: T renders exactly what its field names render. Expected: identical SQL.
  # Why: the equivalence holds on the engine that uses RETURNING too.
  # ─────────────────────────────────────────────────────────────────────────────
  # ─────────────────────────────────────────────────────────────────────────────
  # "Before any write", pinned by the statements the pool was handed, not by a row count a rollback would also leave:
  # `returning = T` under DO NOTHING sends no statement at all (not even the id allocation), and a NULL key cell sends
  # no INSERT. Expected: the QueryBuildError, and no INSERT in what the mock received.
  # Why: the maintainer's decision is a refusal before the write, not a write rolled back.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "the typed refusals send no INSERT" begin
    df = DataFrame(driver = ["Senna"], points = [9], grid = [1])
    e = br1836_pg(returned = DataFrame[]) do
      br1836_error(() -> bulk_insert(BR1836_PG_RESULT.objects, df; returning = BR1836Named, on_conflict = :nothing))
    end
    @test e isa QueryBuildError && occursin("on_conflict DO NOTHING can skip a row", e.msg)
    @test isempty(BR1836_STATEMENTS)
    cars = DataFrame(code = Union{Missing, String}["MP4/4", missing], n = [1, 2])
    CarRow = @NamedTuple{code::Union{Nothing, String}, n::Int64}
    e = br1836_pg(returned = DataFrame[]) do
      br1836_error(() -> bulk_insert(BR1836_PG_CAR.objects, cars; returning = CarRow,
                                     on_conflict = (action = :update, target = ["code"], set = ["n"])))
    end
    @test e isa QueryBuildError && occursin("row 2 has no value for code", e.msg)
    @test !any(sql -> occursin(r"^\s*INSERT"i, sql), BR1836_STATEMENTS)
  end

  @testset "the statement is the name list's" begin
    df = DataFrame(driver = ["Senna"], points = [9], grid = [1])
    @test bulk_insert(BR1836_PG_RESULT.objects, df; returning = BR1836Named, show_query = :sql) ==
          bulk_insert(BR1836_PG_RESULT.objects, df; returning = ["id", "points", "grid"], show_query = :sql)
  end
end
