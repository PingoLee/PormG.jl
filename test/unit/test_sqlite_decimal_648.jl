# =============================================================================
# A DecimalField is exact on SQLite, or refused (#648)
#
# SQLite has no exact decimal type. `DECIMAL(p, s)` takes NUMERIC affinity, which converts a value AS
# IT IS STORED to a 64-bit integer or a double — `1.000000000000000000001` stores as the integer `1`,
# with no error. A double keeps 15 significant digits exactly (`DBL_DIG`), so a `DECIMAL(p ≤ 15, s)`
# column holds every value write validation lets into it, and nothing wider is guaranteed to.
#
# The decision #648 records, in two halves:
#   * PormG refuses to CREATE a column SQLite cannot honour (`BackendCapabilityError` from the SQLite
#     `field_to_column`, which every DDL path shares). An existing wide column is left alone, and the
#     migration that narrows one still plans.
#   * What it does create reads back as the exact `Decimals.Decimal` that was written — the type
#     PostgreSQL already delivers — so `list(:json)` emits PostgreSQL's text, not `1.23456789e6`.
#
# Hermetic: mock connections for the renderers, temporary / in-memory SQLite for everything that
# executes. No live database.
# =============================================================================
# julia --project=test/integration test/unit/test_sqlite_decimal_648.jl

using Test
using Logging
using DataFrames
using PormG
# The end-to-end testsets open a real (temporary) SQLite file, so they need the weakdep extension.
# `runtests.jl` loads it for the whole suite; this guard is what makes the file runnable alone.
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
import PormG: Configuration, Migrations, Dialect, Models, BackendCapabilityError, CDecimal
import PormG.ConnectionPool: fetch, close_pool!, SQLiteConnectionPool

# Suffixed names: `runtests.jl` includes every unit file into ONE module. The renderers never touch
# the connection, so an empty subtype is all they need.
struct Dec648MockSQLite <: PormG.PormGSQLite end
struct Dec648MockPg <: PormG.PormGPostgres end

_dec648_ledger(amount) = Models.Model("ledger648",
    id     = Models.IDField(),
    amount = amount,
    note   = Models.CharField(max_length = 50, null = true))

# ─────────────────────────────────────────────────────────────────────────────
# Renderers: 15 digits is the boundary, on every SQLite DDL path
# `field_to_column` is the one site, and these are its three callers — so each is driven once, at
# 15 (renders) and at 16 (refused). PostgreSQL's `numeric` is exact at any width, so a wider
# width (30) must still render there.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite refuses a DecimalField wider than 15 digits on every DDL path (#648)" begin
    sl = Dec648MockSQLite()
    @test Dialect.SQLITE_EXACT_DECIMAL_DIGITS == 15

    # The boundary itself: 15 is exact, so it renders; 16 is not, so it is refused.
    @test occursin("DECIMAL(15, 4)",
                   Dialect.field_to_column("amount", Models.DecimalField(max_digits = 15, decimal_places = 4), sl))
    @test_throws BackendCapabilityError Dialect.field_to_column("amount",
                   Models.DecimalField(max_digits = 16, decimal_places = 2), sl)

    # The message names the column, the width, and the way out — and carries the phrase the
    # upgrade note tells readers to grep their logs for.
    err = try
        Dialect.field_to_column("amount", Models.DecimalField(max_digits = 20, decimal_places = 2), sl)
        nothing
    catch e
        e
    end
    @test err isa BackendCapabilityError
    @test occursin("\"amount\"", err.msg)
    @test occursin("max_digits = 20", err.msg)
    @test occursin("SQLite has no exact decimal type", err.msg)
    @test occursin("max_digits <= 15", err.msg)

    # A `db_column` names the PHYSICAL column, as every other `field_to_column` message does.
    err_col = try
        Dialect.field_to_column("amount",
            Models.DecimalField(max_digits = 18, decimal_places = 2, db_column = "amount_eur"), sl)
        nothing
    catch e
        e
    end
    @test err_col isa BackendCapabilityError && occursin("\"amount_eur\"", err_col.msg)

    # The three callers, each through the shared renderer: CREATE TABLE, ADD COLUMN, and the table
    # rebuild that is also SQLite's ALTER.
    narrow = _dec648_ledger(Models.DecimalField(max_digits = 15, decimal_places = 2))
    wide   = _dec648_ledger(Models.DecimalField(max_digits = 16, decimal_places = 2))
    @test occursin("DECIMAL(15, 2)", Dialect.create_table(sl, narrow))
    @test_throws BackendCapabilityError Dialect.create_table(sl, wide)
    @test occursin("DECIMAL(15, 2)", Dialect.add_field(sl, "ledger648", "amount",
                                                       Models.DecimalField(max_digits = 15, decimal_places = 2)))
    @test_throws BackendCapabilityError Dialect.add_field(sl, "ledger648", "amount",
                                                          Models.DecimalField(max_digits = 16, decimal_places = 2))
    @test occursin("DECIMAL(15, 2)", Dialect.rebuild_table(sl, narrow))
    @test_throws BackendCapabilityError Dialect.rebuild_table(sl, wide)

    # Only a DecimalField is measured: a FloatField is a double by declaration, not a promise of
    # exact digits, so it has nothing to refuse.
    @test occursin("REAL", Dialect.field_to_column("ratio", Models.FloatField(), sl))

    # PostgreSQL is untouched.
    pg = Dec648MockPg()
    @test occursin("decimal(30, 6)",
                   Dialect.field_to_column("lat", Models.DecimalField(max_digits = 30, decimal_places = 6), pg))
end

# ─────────────────────────────────────────────────────────────────────────────
# The compiler never refuses: a wide column stays comparable on both sides
# `column_spec` compiles the DECLARED and the LIVE side through `_get_column_type`, not through
# `field_to_column`. A throw on the live side would block the very migration that narrows a wide
# column, so this pins that the refusal never reached the compiler — on either side of the diff.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the migration compiler reads a wide SQLite decimal without refusing it (#648)" begin
    sl = Dec648MockSQLite()
    wide20 = Models.DecimalField(max_digits = 20, decimal_places = 2)
    narrow15 = Models.DecimalField(max_digits = 15, decimal_places = 2)

    spec = Migrations.column_spec(wide20, sl; name = "amount")
    @test spec.type == CDecimal(20, 2)
    @test spec.raw == "DECIMAL(20, 2)"

    # Both directions of a delta, and a whole table — no throw, and the width change is seen.
    @test !isempty(Migrations.column_delta(narrow15, wide20, sl; name = "amount").changed)
    @test !isempty(Migrations.column_delta(wide20, narrow15, sl; name = "amount").changed)
    live = Migrations.live_table(_dec648_ledger(wide20), sl)
    @test live.columns["amount"].type == CDecimal(20, 2)
end

# ─────────────────────────────────────────────────────────────────────────────
# Reading an existing schema never refuses (#648)
# inspectdb builds a model from the live catalog and renders no DDL, so a database created before
# this change — or by another tool — can still be imported. The model it emits keeps the real width;
# migrating THAT model is what gets refused.
# ─────────────────────────────────────────────────────────────────────────────
@testset "importing a wide SQLite DECIMAL column does not refuse (#648)" begin
    model = with_logger(NullLogger()) do
        Migrations.convertSQLToModel(
            "CREATE TABLE \"ledger648\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT, \"amount\" DECIMAL(20, 2) NOT NULL);")
    end
    amount = model.fields["amount"]
    @test amount isa Models.sDecimalField
    @test amount.max_digits == 20 && amount.decimal_places == 2
end

# ── End to end, through `makemigrations` ─────────────────────────────────────────────────────────

function _dec648_write_models(path::AbstractString; max_digits::Int, note_length::Int = 50, extra::Bool = false)
    extra_line = extra ? "    memo = Models.CharField(max_length = 20, null = true),\n" : ""
    write(path, "module models\nimport PormG.Models\n" *
                "Ledger648 = Models.Model(\n    id = Models.IDField(),\n" *
                "    amount = Models.DecimalField(max_digits = $(max_digits), decimal_places = 2),\n" *
                extra_line *
                "    note = Models.CharField(max_length = $(note_length), null = true)\n)\nend\n")
end

_dec648_quiet(f) = with_logger(f, NullLogger())

# Runs `f(pool, settings, models_path, pending)` inside a throwaway folder and SQLite file.
function _dec648_sandbox(f, tag::AbstractString)
    dir = mktempdir()
    pool = nothing
    try
        cd(dir) do
            folder = "db648$(tag)"
            mkpath(folder)
            # Absolute: `makemigrations` `include`s it, and a relative include resolves against the
            # including source file, not the working directory.
            models_path = joinpath(dir, folder, "models.jl")
            pending = joinpath(folder, "migrations", "pending_migrations.jl")
            pool = SQLiteConnectionPool(joinpath(dir, "d648$(tag).sqlite"); pool_size = 1)
            settings = Configuration.Settings(connections = pool, db_def_folder = folder)
            settings.change_db = true
            f(pool, settings, models_path, pending)
        end
    finally
        pool === nothing || close_pool!(pool)
        rm(dir; recursive = true, force = true)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# makemigrations refuses a new wide column before writing a plan (#648)
# The planner renders DDL at plan time, so the refusal surfaces at `makemigrations` — with the
# typed error, not a warning a catch-all turned it into — and no pending file is left for a
# `migrate` to apply half of.
# ─────────────────────────────────────────────────────────────────────────────
@testset "makemigrations refuses a new DecimalField wider than 15 digits (#648)" begin
    _dec648_sandbox("a") do pool, settings, models_path, pending
        _dec648_write_models(models_path; max_digits = 16)
        @test_throws BackendCapabilityError _dec648_quiet(() ->
            Migrations.makemigrations(pool, settings; path = models_path, interactive = false))
        @test !isfile(pending)

        # 15 is the widest SQLite honours, and it plans.
        _dec648_write_models(models_path; max_digits = 15)
        _dec648_quiet(() -> Migrations.makemigrations(pool, settings; path = models_path, interactive = false))
        @test isfile(pending) && occursin("DECIMAL(15, 2)", read(pending, String))
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# An existing wide column: untouched until PormG would re-create it (#648)
# The table is built exactly as PormG rendered it before this change — the same DDL with the old
# width — so this is the database an upgrading SQLite app has. Four things must hold at once: an
# unchanged model plans nothing (no churn), a bare ADD COLUMN plans (no rebuild, so nothing
# re-creates the wide column), a change that REBUILDS the table is refused (the rebuild would
# re-create it), and narrowing the width plans — and applies — the rebuild that fixes it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "an existing wide SQLite decimal column is left alone until it would be re-created (#648)" begin
    _dec648_sandbox("b") do pool, settings, models_path, pending
        # What a pre-#648 PormG created: today's DDL for the same model at width 15, widened back.
        legacy_ddl = replace(Dialect.create_table(pool, _dec648_ledger(Models.DecimalField(max_digits = 15, decimal_places = 2))),
                             "DECIMAL(15, 2)" => "DECIMAL(20, 2)")
        @test occursin("DECIMAL(20, 2)", legacy_ddl)
        fetch(pool, legacy_ddl)
        fetch(pool, "INSERT INTO ledger648 (amount, note) VALUES ('12345.67', 'kept');")
        plan!() = _dec648_quiet(() -> Migrations.makemigrations(pool, settings; path = models_path, interactive = false))

        # Unchanged model: both sides compile to `CDecimal(20, 2)`, so there is nothing to plan.
        _dec648_write_models(models_path; max_digits = 20)
        plan!()
        @test !isfile(pending)

        # A nullable, defaultless column is a bare `ADD COLUMN` on SQLite — no rebuild, no refusal.
        _dec648_write_models(models_path; max_digits = 20, extra = true)
        plan!()
        @test isfile(pending) && occursin("ADD COLUMN", read(pending, String))
        rm(pending)

        # Changing ANOTHER column rebuilds the table, and a rebuild re-creates every column — so the
        # wide one is refused even though it did not change. The message says so.
        _dec648_write_models(models_path; max_digits = 20, note_length = 80)
        err = try
            plan!()
            nothing
        catch e
            e
        end
        @test err isa BackendCapabilityError
        @test occursin("rebuilds a SQLite table", err.msg)
        @test !isfile(pending)

        # The remedy the message names: narrow the width in that same change. It rides the same
        # rebuild, which renders only the DESIRED model — so the live `DECIMAL(20, 2)` never throws.
        _dec648_write_models(models_path; max_digits = 15, note_length = 80)
        plan!()
        @test isfile(pending)
        plan_text = read(pending, String)
        @test occursin("DECIMAL(15, 2)", plan_text) && !occursin("DECIMAL(20, 2)", plan_text)

        # And it applies. A rebuild drops the old table, so the destructive guard asks for consent.
        _dec648_quiet(() -> Migrations.migrate(pool, settings; interactive = false, destructive = true))
        info = DataFrame(fetch(pool, "PRAGMA table_info(ledger648);"))
        @test only(info[info.name .== "amount", :type]) == "DECIMAL(15, 2)"
        row = DataFrame(fetch(pool, "SELECT amount, note FROM ledger648;"))
        @test only(row.note) == "kept"
        @test only(row.amount) == 12345.67
    end
end

# ── The read half: what PormG creates reads back exact ───────────────────────────────────────────

const _D648_D = PormG.QueryBuilder.Decimals   # through PormG: `Decimals` is not in `[targets].test`
const _D648_KEY = normpath(joinpath(@__DIR__, "pormg648_dec"))
const _D648_POOL = SQLiteConnectionPool(":memory:"; pool_size = 1)
PormG.config[_D648_KEY] = Configuration.Settings(
    connections = _D648_POOL, change_data = true, db_def_folder = _D648_KEY)

# `v` is the widest column SQLite honours at scale 4. `Legacy` is declared at a width PormG now
# refuses to CREATE — its table is built by hand below, the way an older PormG or another tool left it.
PormG.@models_module Dec648 "pormg648_dec" begin
    Amount = Models.Model("dec648_amount",
        id    = Models.IDField(),
        label = Models.CharField(max_length = 40),
        v     = Models.DecimalField(max_digits = 15, decimal_places = 4, null = true))
    Legacy = Models.Model("dec648_legacy",
        id = Models.IDField(),
        v  = Models.DecimalField(max_digits = 20, decimal_places = 2, null = true))
    # A unique lookup column, which `get_or_create` needs for its conflict target.
    Keyed = Models.Model("dec648_keyed",
        id   = Models.IDField(),
        code = Models.CharField(max_length = 20, unique = true),
        v    = Models.DecimalField(max_digits = 15, decimal_places = 4, null = true))
end
import .Dec648 as D648

# DDL through PormG's own renderer, so the column under test is the one a migration creates.
fetch(_D648_POOL, Dialect.create_table(_D648_POOL, D648.Amount))
fetch(_D648_POOL, Dialect.create_table(_D648_POOL, D648.Keyed))
# The legacy table: today's DDL for the same shape at width 15, widened back to what `Legacy` declares.
fetch(_D648_POOL, replace(Dialect.create_table(_D648_POOL,
        Models.Model("dec648_legacy", id = Models.IDField(),
                     v = Models.DecimalField(max_digits = 15, decimal_places = 2, null = true))),
    "DECIMAL(15, 2)" => "DECIMAL(20, 2)"))

_d648_parts(d) = (Int(d.s), d.c, Int(d.q))

# ─────────────────────────────────────────────────────────────────────────────
# Every read terminal hands back the written Decimal (#648)
# One value per way a decimal reaches the column — a String, a `Decimal`, a `Float64`, an integer —
# and one per shape SQLite stores it in (INTEGER for a whole value, REAL otherwise). Each read
# terminal is asserted, because each consults the parsers through its own path: `list()` and
# `list(:dict)` through `_list_raw`, `DataFrame` separately (#582), and the wildcard through the
# `SELECT *` recorder rather than a named projection.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a SQLite DecimalField reads back as the Decimal that was written (#648)" begin
    written = [
        ("str15",   "12345678901.2345",              (0, 123456789012345, -4)),  # 15 digits, as text
        ("dec15",   _D648_D.Decimal(1, 999999999999999, -4), (1, 999999999999999, -4)),
        ("float",   1234567.89,                      (0, 123456789, -2)),        # was 1.23456789e6 in JSON
        ("whole",   14,                              (0, 14, 0)),                # stored as INTEGER
        ("tenth",   0.1,                             (0, 1, -1)),                # bound as the text "0.1"
    ]
    for (label, value, _) in written
        D648.Amount.objects.create("label" => label, "v" => value)
    end
    expected = Dict(label => parts for (label, _, parts) in written)

    q() = D648.Amount.objects.filter("label__@in" => first.(written)).order_by("id")

    # list() — the row terminal, and the one `get()`/`first()` go through.
    for r in q().values("label", "v").list()
        @test r[:v] isa _D648_D.Decimal
        @test _d648_parts(r[:v]) == expected[r[:label]]
    end
    # list(:dict), DataFrame, and the wildcard — three more routes to the same parser.
    @test all(d -> d[:v] isa _D648_D.Decimal, q().values("label", "v").list(:dict))
    df = DataFrame(q().values("label", "v"))
    @test all(v -> v isa _D648_D.Decimal, df.v)
    @test all(r -> r[:v] isa _D648_D.Decimal, q().list())
    @test all(r -> r[:v] isa _D648_D.Decimal, q().values("*").list())

    # list(:json) now emits PostgreSQL's text for the same values: exact digits, as numbers.
    json = D648.Amount.objects.filter("label__@in" => ["float", "whole", "tenth"]).
        values("v").order_by("id").list(:json)
    @test json == "[{\"v\":1234567.89},{\"v\":14},{\"v\":0.1}]"
end

# ─────────────────────────────────────────────────────────────────────────────
# The premise, measured: 15 significant digits survive SQLite's storage (#648)
# The parser is exact only if SQLite's text->double conversion keeps every 15-digit value distinct.
# SQLite documents about 15.95 digits; this checks it on the linked library across 500 values
# spread over the column's whole range, with the fractional digits populated. A failure here shows up
# as a `Float64` coming back (the parser declines what it cannot prove), never as a wrong Decimal —
# which is also what makes it the right thing to measure rather than assume.
# ─────────────────────────────────────────────────────────────────────────────
@testset "every 15-digit value round-trips through SQLite storage exactly (#648)" begin
    # Deterministic spread, no RNG: a large odd multiplier mod 10^15 walks the coefficient range.
    coeffs = [mod(BigInt(i) * 7_919_000_003_311 + 1_234_567_890_123, BigInt(10)^15) for i in 1:500]
    values = [_D648_D.Decimal(isodd(i) ? 1 : 0, c, -4) for (i, c) in enumerate(coeffs)]
    PormG.bulk_insert(D648.Amount.objects,
        DataFrame(label = fill("sweep", length(values)), v = values))

    rows = D648.Amount.objects.filter("label" => "sweep").values("v").order_by("id").list()
    @test length(rows) == length(values)
    back = [r[:v] for r in rows]
    @test count(v -> !(v isa _D648_D.Decimal), back) == 0
    @test count(i -> back[i] != values[i], eachindex(values)) == 0
end

# ─────────────────────────────────────────────────────────────────────────────
# A column wider than 15 digits keeps its raw cells (#648)
# PormG will not create one, but one can exist. SQLite may already have rounded what it holds, so
# rebuilding a Decimal from it would present a guess as an exact value. No parser runs: the cell
# arrives as SQLite stored it, exactly as before this change.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a wider-than-15-digit SQLite column reads raw, not as a guessed Decimal (#648)" begin
    fetch(_D648_POOL, "INSERT INTO dec648_legacy (v) VALUES ('12345678901234567.89'), ('14'), ('0.5');")
    back = [r[:v] for r in D648.Legacy.objects.values("v").order_by("id").list()]
    @test !any(v -> v isa _D648_D.Decimal, back)
    @test back[2] === 14 && back[3] === 0.5
end

# ─────────────────────────────────────────────────────────────────────────────
# Every write terminal returns a parsed row (#648, #800)
# #648 pinned `create()` and `update_or_create` as returning SQLite's raw number, because they read
# their row back without the query parsers, and `get_or_create` as parsed, because it reads through
# `first()` — so that the day either path changed, the docs listing it would fail here. #800 is that
# day: the written row now goes through the model fields' parsers (`_row_to_field_keyed_dict`), so all
# three agree with a re-read, and the docs no longer list them as raw.
# ─────────────────────────────────────────────────────────────────────────────
@testset "every write terminal returns the Decimal (#648, #800)" begin
    row = D648.Amount.objects.create("label" => "raw-create", "v" => "12.5")
    @test row[:v] isa _D648_D.Decimal && _d648_parts(row[:v]) == (0, 125, -1)

    # `update_or_create`, both arms: the SQLite read-back after the upsert.
    urow, ucreated = D648.Keyed.objects.update_or_create("code" => "u800"; defaults = ["v" => "12.5"])
    @test ucreated
    @test urow[:v] isa _D648_D.Decimal && _d648_parts(urow[:v]) == (0, 125, -1)
    urow, ucreated = D648.Keyed.objects.update_or_create("code" => "u800"; defaults = ["v" => "7.25"])
    @test !ucreated
    @test urow[:v] isa _D648_D.Decimal && _d648_parts(urow[:v]) == (0, 725, -2)

    # The miss inserts, then reads the row back through `first()`…
    kept, created = D648.Keyed.objects.get_or_create("code" => "k648"; defaults = ["v" => "12.5"])
    @test created
    @test kept[:v] isa _D648_D.Decimal && _d648_parts(kept[:v]) == (0, 125, -1)
    # …and the hit is a plain `first()`.
    again, created_again = D648.Keyed.objects.get_or_create("code" => "k648")
    @test !created_again
    @test again[:v] isa _D648_D.Decimal && again[:v] == kept[:v]
end

# ─────────────────────────────────────────────────────────────────────────────
# A declared decimal over a column reads as that column does when it declares the column's width (#1276)
# `Coalesce("v", "v")` holds the column's own value, so declared at the column's `numeric(15,4)` it
# reads through #648's exact parser, as `v` alone does: the written Decimal, or, when the stored value
# has more places than the scale (here 1234567.123456789), that value rounded to it (#1110).
# Declared bare `numeric`, which names no width, it is the computed number: 15 significant digits, a
# Decimal for every row. Measured on SQLite 3.45 through this file's in-memory database. Expected SQL:
# CAST(COALESCE("Tb"."v", "Tb"."v") AS NUMERIC(15,4))
# Why: before #1276 the declaration was compared as `DecimalField()`'s (10, 2), so `numeric(15,4)` over
# this column read as computed, and the out-of-width row came back a rounded Decimal.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a declared decimal at its column's width reads as the column (#1276)" begin
    fetch(_D648_POOL, "INSERT INTO dec648_amount (label, v) VALUES ('fit1276', '12345678901.2345'), ('unfit1276', 1234567.123456789);")
    read_back(expr) = Dict(r[:label] => r[:x] for r in
        D648.Amount.objects.filter("label__@in" => ["fit1276", "unfit1276"]).values("label", "x" => expr).list())
    column = read_back("v")
    declared = read_back(PormG.Functions.Coalesce("v", "v"; output_field = "numeric(15,4)"))
    bare = read_back(PormG.Functions.Coalesce("v", "v"; output_field = "numeric"))
    # The column itself: the written Decimal, and past its scale the value rounded to it (#1110; it
    # read the raw REAL before), as PostgreSQL's numeric(15,4) holds it.
    @test column["fit1276"] isa _D648_D.Decimal && _d648_parts(column["fit1276"]) == (0, 123456789012345, -4)
    @test column["unfit1276"] isa _D648_D.Decimal && _d648_parts(column["unfit1276"]) == (0, 12345671235, -4)
    # Declared at the column's width: the same values, by the same parser.
    @test declared["fit1276"] isa _D648_D.Decimal && declared["fit1276"] == column["fit1276"]
    @test declared["unfit1276"] isa _D648_D.Decimal && declared["unfit1276"] == column["unfit1276"]
    # Declared with no width: the computed number, a 15-digit Decimal on every row.
    @test bare["fit1276"] isa _D648_D.Decimal && _d648_parts(bare["fit1276"]) == (0, 123456789012345, -4)
    @test bare["unfit1276"] isa _D648_D.Decimal && _d648_parts(bare["unfit1276"]) == (0, 123456712345679, -8)
end

# ─────────────────────────────────────────────────────────────────────────────
# What: a `Float32` and a `Float16` written to a `DecimalField` by `create`, `update`, `bulk_insert` and
#   `bulk_update`, then found by a filter on the same value, alone and in an `@in` list; and a `BigFloat` written.
# Expected: the column holds the decimal the float's shortest text spells (`1.1f0` is 1.1), and the filter finds it. The
#   stored text is read with SQL, since a PormG read rounds the value to the column's scale and hides the difference.
# Why: the width check measured `1.1`, and the write bound the widened double, `1.1000000238418579`: SQLite stored 17
#   digits in a column of four decimal places.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a narrow float in a DecimalField is the decimal it spells" begin
    q(label) = D648.Amount.objects.filter("label" => label)
    stored(label) = only(fetch(_D648_POOL, "SELECT CAST(v AS TEXT) AS v FROM dec648_amount WHERE label = '$(label)';")).v
    D648.Amount.objects.create("label" => "f32", "v" => 1.1f0)
    D648.Amount.objects.create("label" => "f16", "v" => Float16(0.1))
    @test (stored("f32"), stored("f16")) == ("1.1", "0.1")
    q("f16").update("v" => 2.3f0)
    @test stored("f16") == "2.3"
    bulk_insert(D648.Amount.objects, DataFrame(label = ["b32"], v = Float32[7.7]))
    @test stored("b32") == "7.7"
    bulk_update(D648.Amount.objects, DataFrame(label = ["b32"], v = Float32[8.8]); columns = ["v"], match_on = ["label"])
    @test stored("b32") == "8.8"
    @test q("f32").filter("v" => 1.1f0).count() == 1
    @test q("f32").filter("v__@in" => Float32[1.1, 2.2]).count() == 1
    # A list with an integer beside the float, and an alias over the column, compare with the same decimal.
    @test q("f32").filter("v__@in" => Any[1.1f0, 2]).count() == 1
    @test q("f32").filter("v__@nin" => Any[1.1f0, 2]).count() == 0
    for x in (PormG.Functions.Max("v"), PormG.Functions.Coalesce("v", 0), PormG.Functions.Sum("v"))
        @test length(q("f32").values("label", "x" => x).filter("x" => 1.1f0).list()) == 1
        @test length(q("f32").values("label", "x" => x).filter("x__@in" => Any[1.1f0, 2]).list()) == 1
    end
    D648.Amount.objects.create("label" => "big", "v" => big"2.5")   # raised a MethodError
    @test stored("big") == "2.5"
    # A match key finds the row the same float wrote.
    D648.Amount.objects.create("label" => "key", "v" => 3.3f0)
    @test bulk_update(D648.Amount.objects, DataFrame(v = Float32[3.3], label = ["key2"]); columns = ["label"], match_on = ["v"]).count == 1
    @test stored("key2") == "3.3"
    # The refusal names the field at fault, not the `BigFloat` beside it.
    e = try bulk_insert(D648.Amount.objects, DataFrame(v = [big"2.5"], label = ["x"^41])); nothing catch err; err end
    @test e isa PormG.InvalidValueError && occursin("label", sprint(showerror, e))
    e = try bulk_insert(D648.Amount.objects, DataFrame(v = [NaN], label = ["nan"])); nothing catch err; err end
    @test e isa PormG.InvalidValueError && occursin("non-finite", sprint(showerror, e))
    D648.Amount.objects.filter("label__@in" => ["f32", "f16", "big", "b32", "key2"]).delete()
end

# ─────────────────────────────────────────────────────────────────────────────
# What: the text a `Float64` binds in a write to a `DecimalField` and in a filter, and what a `Decimal` and a `FloatField`
#   bind.
# Expected: the short text that is the same double (`0.1`); a whole number with no `.0`; a `Decimal` as itself, however
#   wide; a `FloatField`'s write in its shortest text too (#2054), and its narrow float in a filter at the widened double the column holds.
# Why: `%.17g` gave `0.10000000000000001`. PostgreSQL and MySQL compare a `numeric` exactly, so `filter("v" => 0.1)`
#   found no row although `create("v" => 0.1)` had stored 0.1000.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a Float64 against a decimal binds its shortest text" begin
    params(q) = q.list(show_query = :params)
    @test params(D648.Amount.objects.filter("v" => 0.1)) == Any["0.1"]
    # A whole number against an integer column keeps its digits: PostgreSQL's bigint takes no `1e+15`.
    @test params(D648.Amount.objects.filter("id" => 1e15)) == Any["1000000000000000"]
    @test params(D648.Amount.objects.filter("id__@in" => [1e15, 2.0])) == Any["1000000000000000", "2"]
    txt = Models.float_decimal_text
    @test (txt(0.1), txt(1234567.89), txt(-2.675)) == ("0.1", "1234567.89", "-2.675")
    @test (txt(3.0), txt(-0.0), txt(1e15), txt(2.0^53)) == ("3", "-0", "1000000000000000", "9007199254740992")
    @test (txt(1e17), txt(1e23)) == ("1e+17", "1e+23")
    for v in (0.1, 1 / 3, 1e23, 5e-324, 1.7976931348623157e308, 1e22, -2.675, nextfloat(1.0))
        @test parse(Float64, txt(v)) === v
    end
    @test D648.Amount.objects.create("label" => "x", "v" => 0.1; show_query = :params) == Any["x", "0.1"]
    wide = _D648_D.Decimal(0, 1, 400)
    @test params(D648.Amount.objects.filter("v" => wide)) == Any[Models.format_number_sql(wide)]
    Lap = Models.Model("dec648_lap"; id = Models.IDField(), gap = Models.FloatField())
    Lap.connect_key = _D648_KEY
    @test params(Lap.objects.filter("gap" => 0.1)) == Any["0.1"]
    @test params(Lap.objects.filter("gap" => 1.1f0)) == Any["1.1000000238418579"]
    @test Lap.objects.create("gap" => 0.1; show_query = :params) == Any["0.1"]
end
