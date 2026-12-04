# ============================================================
# test/unit/test_bulk_interrupt_bare_1866.jl
#
# #1866 — a Ctrl-C while a bulk frame is formatted leaves PormG as the bare `InterruptException`.
#
# CONTRACT being tested:
#   `bulk_insert`, `bulk_update` and `bulk_copy` format each row (or cell) inside a `try`. Their
#   `catch` rethrew only PormG's own errors and turned anything else into
#   `InvalidValueError("The row failed validation or formatting (InterruptException).", :other)`, so a
#   Ctrl-C that landed in the loop left PormG as a `UsageError` naming whatever row the loop was on.
#   The `bulk_insert`/`bulk_update` catch also ran the depuration pass (every formatter of the row,
#   again) before converting. Since #1723 a Ctrl-C during a statement leaves PormG bare, so
#   `e isa InterruptException && rethrow()` sees it; before the statement it did not.
#
#   Now the interrupt is rethrown first in each catch: the call raises `InterruptException()`, no
#   `InvalidValueError` is built, and the depuration pass does not run. The value checks a cell goes
#   through (`_validate_duration_value`) do the same, so an interrupt inside a check is not reported
#   as a type mismatch either. Interrupt only: `StackOverflowError` and `OutOfMemoryError` keep the
#   handling they had (#1723's decision).
#
#   A refused value is unchanged: it still raises the `InvalidValueError` that names its row and field.
#
# How the interrupt is raised: the trap cell's formatter (the field's `formatter` slot, or a
# `format_duration_sql` method for a type this file owns) throws `InterruptException` the FIRST time
# it sees the cell and returns the value afterwards, as one Ctrl-C would. One-shot matters: the
# depuration pass rethrows an interrupt it raises itself, so a formatter that threw every time would
# have surfaced a bare interrupt before the fix too, and the test would prove nothing. The trap
# counts its calls: 1 means nothing re-ran the formatter after the interrupt (the depuration pass did,
# before the fix: 2).
#
# Hermetic: mock PostgreSQL and SQLite pools. bulk_insert/bulk_update run with `show_query = :dict`
# (the rows are formatted before a statement is built); bulk_copy formats only when it executes, so it
# runs inside `with_tx_context`, as `test_bulk_copy_cell_errors.jl` does, and raises before the COPY
# reaches the driver.
#
# julia --project=test/integration test/unit/test_bulk_interrupt_bare_1866.jl
# ============================================================

using Test
using Dates
using Logging
using DataFrames
using PormG
using PormG.Models: Model, CharField, DateField, DurationField, IDField
using PormG.QueryBuilder: bulk_insert, bulk_update, bulk_copy
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct BulkInterrupt1866MockPg <: PormG.PormGPostgres end
struct BulkInterrupt1866MockSl <: PormG.PormGSQLite end
# The SQLite chunk cap reads the library version for its bind-parameter limit; a modern build.
PormG.backend_sqlite_version(::BulkInterrupt1866MockSl) = 3045000
PormG.config["bi1866_pg"] = PormG.Configuration.Settings(connections = BulkInterrupt1866MockPg(), change_data = true)
PormG.config["bi1866_sl"] = PormG.Configuration.Settings(connections = BulkInterrupt1866MockSl(), change_data = true)

# ─────────────────────────────────────────────────────────────────────────────
# The one-shot trap. `armed` is set before each call; the first visit to the trap cell disarms it and
# throws, every later visit returns the value.
# ─────────────────────────────────────────────────────────────────────────────
mutable struct Bi1866Trap
  armed::Bool
  calls::Int
end
const BI1866_TRAP = Bi1866Trap(false, 0)
bi1866_arm!() = (BI1866_TRAP.armed = true; BI1866_TRAP.calls = 0; nothing)

function bi1866_spring!()
  BI1866_TRAP.calls += 1
  if BI1866_TRAP.armed
    BI1866_TRAP.armed = false
    throw(InterruptException())
  end
  return nothing
end

# The driver code "BOO" in row 3 is the trap cell of the text column.
const BI1866_TRAP_CODE = "BOO"
bi1866_code_formatter(value) = (value == BI1866_TRAP_CODE && bi1866_spring!(); value)

# A lap time of a type this file owns, for the duration column: `format_duration_sql` is what the
# duration check (`_validate_duration_value`) and the duration write formatter both call, so the trap
# springs inside the CHECK, the first of the two to run.
struct Bi1866Lap end
PormG.Models.format_duration_sql(::Bi1866Lap) = (bi1866_spring!(); "00:01:30")

# F1 results: a three-letter driver code, the race date and the fastest lap.
bi1866_result(key) = begin
  m = Model("bi1866_result",
    id = IDField(), code = CharField(max_length = 3),
    date = DateField(null = true), fastestlaptime = DurationField(null = true))
  m.connect_key = key
  m.fields["code"].formatter = bi1866_code_formatter
  m
end
const BI1866_MODELS = (pg = bi1866_result("bi1866_pg"), sl = bi1866_result("bi1866_sl"))

# Three rows of the 1988 season; `column` in row 3 carries `value`.
function bi1866_frame(column::Symbol, value)
  cols = Dict{Symbol, Vector{Any}}(
    :code => Any["SEN", "PRO", "MAN"],
    :date => Any[Date(1988, 4, 3), Date(1988, 5, 1), Date(1988, 5, 15)],
    :fastestlaptime => Any[Minute(1) + Second(32), Minute(1) + Second(31), Minute(1) + Second(30)])
  cols[column][3] = value
  return DataFrame(id = [1, 2, 3], code = cols[:code], date = cols[:date], fastestlaptime = cols[:fastestlaptime])
end

# Run one writer and return what it raised, or `nothing`. No `try` inside the writer's own `catch`
# hides what reaches the caller: this is the caller.
function bi1866_raised(writer::Symbol, model, df)
  try
    if writer === :bulk_insert
      bulk_insert(model.objects, select(df, Not(:id)); show_query = :dict)
    elseif writer === :bulk_update
      bulk_update(model.objects, df; columns = ["code", "date", "fastestlaptime"], match_on = ["id"], show_query = :dict)
    else
      PormG.Configuration.with_tx_context(PormG.config[model.connect_key].connections, :mock_tx_conn) do
        bulk_copy(model.objects, select(df, Not(:id)))
      end
    end
    nothing
  catch e
    e
  end
end

# bulk_copy's outer `catch` logs every failure with `@error "Error in bulk_copy"` before rethrowing
# (`test_bulk_copy_cell_errors.jl` pins it); it logs an interrupt as it did before. bulk_insert and
# bulk_update log nothing on this path.
bi1866_logs(f, writer::Symbol) = writer === :bulk_copy ?
  (@test_logs (:error, "Error in bulk_copy") min_level = Logging.Warn f()) :
  (@test_logs min_level = Logging.Warn f())

const BI1866_RUNS = ((:pg, :bulk_insert), (:pg, :bulk_update), (:pg, :bulk_copy),
                     (:sl, :bulk_insert), (:sl, :bulk_update))   # bulk_copy is PostgreSQL's COPY

@testset "#1866: a Ctrl-C while a bulk frame is formatted leaves PormG bare" begin
  # Expected: `InterruptException()` itself, and the trap visited once. Before the fix: an
  # `InvalidValueError` (`kind = :other`, "The row failed validation or formatting
  # (InterruptException).", row 3); for bulk_insert and bulk_update only after the depuration pass had
  # visited the trap a second time (bulk_copy has no depuration pass, so there only the type tells).
  @testset "$backend $writer: the formatter is interrupted at row 3" for (backend, writer) in BI1866_RUNS
    model = BI1866_MODELS[backend]
    bi1866_arm!()
    err = bi1866_logs(writer) do
      bi1866_raised(writer, model, bi1866_frame(:code, BI1866_TRAP_CODE))
    end
    @test typeof(err) === InterruptException
    @test !(err isa PormG.PormGError)
    @test BI1866_TRAP.calls == 1   # the depuration pass did not re-run the row's formatters
  end

  # The duration CHECK runs before the formatter. Its catch turned anything that was not a duration
  # value into a type mismatch (`_type_mismatch_error`, an `InvalidValueError`), which the writer's
  # catch then passed on as one of PormG's own errors: fixing the writers alone would not have helped.
  @testset "$backend $writer: the duration check is interrupted at row 3" for (backend, writer) in BI1866_RUNS
    model = BI1866_MODELS[backend]
    bi1866_arm!()
    err = bi1866_logs(writer) do
      bi1866_raised(writer, model, bi1866_frame(:fastestlaptime, Bi1866Lap()))
    end
    @test typeof(err) === InterruptException
    @test BI1866_TRAP.calls == 1
  end

  @testset "the duration check alone rethrows the interrupt, not a type mismatch" begin
    bi1866_arm!()
    err = try
      PormG.QueryBuilder._validate_duration_value(BI1866_MODELS.pg, "fastestlaptime", Bi1866Lap(), "create")
      nothing
    catch e
      e
    end
    @test typeof(err) === InterruptException
    # Not armed, the same value passes the check: the trap is the only thing that refuses it.
    @test PormG.QueryBuilder._validate_duration_value(BI1866_MODELS.pg, "fastestlaptime", Bi1866Lap(), "create") === true
  end
end

@testset "#1866: a refused value still names its row and field" begin
  # Expected: unchanged by the fix. An impossible date in row 3 raises the located `InvalidValueError`
  # through every writer (#875 for bulk_insert/bulk_update, #869 for bulk_copy), so the interrupt
  # rethrow did not swallow the refusals that share the catch.
  @testset "$backend $writer" for (backend, writer) in BI1866_RUNS
    model = BI1866_MODELS[backend]
    BI1866_TRAP.armed = false
    err = writer === :bulk_copy ?
      (@test_logs (:error, "Error in bulk_copy") min_level = Logging.Warn bi1866_raised(writer, model, bi1866_frame(:date, "1988-13-45"))) :
      bi1866_raised(writer, model, bi1866_frame(:date, "1988-13-45"))
    @test err isa PormG.InvalidValueError
    @test err isa PormG.InvalidValueError && err.row == 3
    @test err isa PormG.InvalidValueError && err.field == "date"
  end
end
