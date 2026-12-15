# =============================================================================
# Lossy ALTERs against a real PostgreSQL server (#803)
#
# The unit file `test/unit/test_lossy_alters.jl` pins the classifier, the plan header and the
# pre-check SQL on mocks, and the whole flow end to end on SQLite. What it cannot show is the half
# only PostgreSQL has — the engine enforces a VARCHAR length, an integer width and a NUMERIC scale,
# and cannot cast text to integer without a `USING`:
#
#   (a) a shorter VARCHAR over a longer value is refused with the row counted; fixed, it applies;
#   (b) bigint → integer over 3e9 is refused;
#   (c) a lower NUMERIC scale rounds, so it needs `destructive = true` and is recorded destructive;
#   (d) text → integer applies through the `USING` #828 added, and a value that does not parse is
#       counted and refused — while a bare ALTER, run by hand, is still rejected by the server;
#   (e) SET NOT NULL over a NULL is refused;
#   (f) fewer NUMERIC whole digits and (g) a byte bound are counted by the server's own arithmetic;
#   (h) text → PositiveIntegerField is reported by `dry_run`, not raised as a query error;
#   (j) a new NOT NULL column with no default is refused over a populated table with the rows
#       counted, and applies over an empty one (#829);
#   (k) `unique = true` over duplicates, (l) a foreign key over an orphan and (m) a CheckConstraint
#       over a failing row are each counted by the server and refused (#830);
#   (n) the pre-16 grammar fallback for `:text_cast` counts what `pg_input_is_valid` counts (#828);
#   (o) a text column with a DEFAULT retypes to integer — the old default is dropped before the
#       `USING`, which PostgreSQL would otherwise try to cast and refuse (#828);
#   (p) text → `inet` parses through its `USING`, a value that is no address is counted, and `inet`
#       → text writes the printed form (`abbrev`), not the masked cast (#28);
#   (q) `inet` → `cidr` counts and refuses an address with bits right of its mask, which the bare
#       ALTER would zero silently; a column of hosts applies (#905).
#   (r) SET NOT NULL marked `handled=pre`: a `Data (pre)` fill lets it apply, and a fill that leaves
#       a NULL fails inside the migration and rolls back, the fill included (#897).
#   (s) text → an `ArrayField` parses each literal through its `USING`, an element-widening array
#       change is a plain ALTER, and a narrowing one converts through text and counts the elements that
#       no longer fit (#28).
#
# Run it under both PostgreSQL drivers: `PORMG_POSTGRES_DRIVER=Postgres` selects Postgres.jl (#788),
# whose parameter typing differs from LibPQ's.
#
# Isolation: a temporary `db_def_folder`, so the plan files are private, and one scratch table plus
# the history rows this file writes (by name), both removed in `finally`. Configured extensions are
# stripped from the copied settings, so no extension DDL runs from here. The shared fixture's own
# tables are neither read nor planned: `include_table` keeps the diff to the scratch table.
#
# julia -t auto --project=test/integration test/integration/test_lossy_alter.jl
# =============================================================================

# This file works on its own scratch tables and reads no F1 row, so it runs on an empty database:
# `common_setup.jl` does not refuse an empty F1 fixture for it (#1933).
isdefined(Main, :PORMG_F1_NOT_READ) || (global PORMG_F1_NOT_READ = true)
if !isdefined(Main, :PormG)
    include("common_setup.jl")
end

# Engine mechanics (#1179): PostgreSQL's in-place `ALTER … USING` path; SQLite rebuilds the table
# instead, and its half is test/unit/test_lossy_alters.jl. Recorded as a skip elsewhere.
if only_on(:postgres, "the lossy-ALTER path is PostgreSQL's in-place ALTER (SQLite's half: test/unit/test_lossy_alters.jl)")

import OrderedCollections: OrderedDict

const _LA803PG_BASE = PormG.config[haskey(PormG.config, "db_2") ? "db_2" : first(keys(PormG.config))]
const _LA803PG_TABLE = "pormg_test_lossy803"
const _LA803PG_NAME = "pormg_test_lossy803"

# A pool on the fixture database with its own temporary folder, change_db on.
function _la803pg_settings()
    cfg = copy(_LA803PG_BASE.db_config_settings)
    delete!(cfg, "extensions")   # no extension DDL from this file
    folder = mktempdir()
    st = PormG.Configuration.Settings(app_env = _LA803PG_BASE.app_env, db_def_folder = folder,
                                      db_config_settings = cfg)
    st.change_db = true
    PormG.Configuration._build_connection_pool!(st, "pormg_test::lossy803")
    return st
end

_la803pg_quiet(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.SimpleLogger(IOBuffer(), Base.CoreLogging.Error))

# The F1 results table, reduced to one column per case. `overrides` replaces one declaration.
function _la803pg_models(; overrides...)
    cols = OrderedDict{Symbol, String}(
        :code   => "Models.CharField(max_length = 20, null = true)",
        :big    => "Models.BigIntegerField(null = true)",
        :points => "Models.DecimalField(max_digits = 10, decimal_places = 4, null = true)",
        :note   => "Models.TextField(null = true)",
        :grid   => "Models.IntegerField(null = true)",
        :bytes  => "Models.BinaryField(null = true)")
    for (k, v) in overrides
        cols[k] = v
    end
    body = join(("    $(k) = $(v)" for (k, v) in cols), ",\n")
    return "module models\nimport PormG.Models\nPormg_test_lossy803 = Models.Model(\"$(_LA803PG_TABLE)\";\n" *
           "    id = Models.IDField(),\n$(body)\n)\nend\n"
end

# Plan the scratch table against the models file the way `makemigrations` does — scoped to that one
# table with `include_table`, so nothing else in the shared fixture is diffed — and write the plan
# with its lossy-ALTER header through the same writer.
function _la803pg_plan!(st, models::String)
    models_path = joinpath(st.db_def_folder, st.model_file)
    write(models_path, models)
    live = PormG.Migrations.read_live_schema(st.connections; include_table = [_LA803PG_TABLE])
    sink = PormG.Migrations.LossyAlter[]
    plan = PormG.Migrations.get_migration_plan(live, PormG.Migrations._load_current_models(models_path),
                                               st.connections, st; interactive = false, lossy_alters = sink)
    _la803pg_quiet(() -> PormG.Migrations._write_pending_plan(st.connections, st, plan;
                                                            models_path = models_path, lossy_alters = sink))
    return sink
end

_la803pg_migrate(st; kw...) =
    _la803pg_quiet(() -> PormG.Migrations.migrate(st.connections, st; interactive = false, name = _LA803PG_NAME, kw...))
_la803pg_sql(st, sql) = DataFrame(PormG.ConnectionPool.fetch(st.connections, sql))
_la803pg_type(st, col) = _la803pg_sql(st, """
    SELECT format_type(atttypid, atttypmod) AS t FROM pg_attribute
     WHERE attrelid = '$(_LA803PG_TABLE)'::regclass AND attname = '$(col)'""").t[1]
_la803pg_err(f) = try f(); nothing catch e; e end

# Each case starts from the base table, created from its own plan, with the rows it needs.
function _la803pg_case(f, rows_sql::String)
    st = _la803pg_settings()
    try
        PormG.ConnectionPool.fetch(st.connections, "DROP TABLE IF EXISTS \"$(_LA803PG_TABLE)\";")
        _la803pg_plan!(st, _la803pg_models())
        @test _la803pg_migrate(st).outcome === :applied
        isempty(rows_sql) || PormG.ConnectionPool.fetch(st.connections, rows_sql)
        f(st)
    finally
        try; PormG.ConnectionPool.fetch(st.connections, "DROP TABLE IF EXISTS \"$(_LA803PG_TABLE)\";"); catch; end
        try; PormG.ConnectionPool.fetch(st.connections, "DELETE FROM pormg_migrations WHERE name = '$(_LA803PG_NAME)';"); catch; end
        try; PormG.Configuration.close_pool!(st.connections); catch; end
        rm(st.db_def_folder; recursive = true, force = true)
    end
end

const _LA803PG_INSERT = "INSERT INTO \"$(_LA803PG_TABLE)\" (code, big, points, note, grid, bytes) VALUES "

# ─────────────────────────────────────────────────────────────────────────────
# (a) A shorter VARCHAR over a longer value: counted, refused, then applied once the data fits
# PostgreSQL would fail the ALTER on the row and roll back; the pre-check says so first, with the
# count, and `destructive = true` does not change that. After the row is shortened the SAME plan
# applies, and the column really is `varchar(5)` — the plan's SQL is untouched by the header.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: a shorter VARCHAR over a longer value is refused, then applies (#803)" begin
    _la803pg_case(_LA803PG_INSERT * "('abcdefghij', 1, 1.5, 'x', 1, NULL);") do st
        sink = _la803pg_plan!(st, _la803pg_models(code = "Models.CharField(max_length = 5, null = true)"))
        @test [(f.kind, f.column, f.bound) for f in sink] == [(:varchar_length, "code", 5)]
        @test only(PormG.Migrations.dry_run(st.connections, st).lossy_alters).rows == 1

        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).rows == 1
        @test _la803pg_type(st, "code") == "character varying(20)"

        PormG.ConnectionPool.fetch(st.connections, "UPDATE \"$(_LA803PG_TABLE)\" SET code = 'abc';")
        @test _la803pg_migrate(st).outcome === :applied
        @test _la803pg_type(st, "code") == "character varying(5)"
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (b) bigint → integer over a value outside int32: refused
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: bigint → integer over 3e9 is refused (#803)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 3000000000, 1.5, 'x', 1, NULL);") do st
        sink = _la803pg_plan!(st, _la803pg_models(big = "Models.IntegerField(null = true)"))
        @test [(f.kind, f.bound) for f in sink] == [(:integer_range, 32)]
        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test _la803pg_type(st, "big") == "bigint"
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (c) A lower NUMERIC scale: applies, rounds, and so needs the destructive opt-in
# Nothing fails here — PostgreSQL rounds `1.2345` to `1.23` — which is exactly why it is data loss.
# Before #803 this applied with no opt-in and a log line; now it is refused without one, applies
# with one, and the history row records it as destructive.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: a lower NUMERIC scale needs destructive = true, then rounds (#803)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.2345, 'x', 1, NULL);") do st
        _la803pg_plan!(st, _la803pg_models(points = "Models.DecimalField(max_digits = 10, decimal_places = 2, null = true)"))
        @test PormG.Migrations.is_destructive(PormG.Migrations.dry_run(st.connections, st))

        err = _la803pg_err(() -> _la803pg_migrate(st))
        @test err isa PormG.Migrations.DestructiveMigrationError
        @test err !== nothing && [f.kind for f in err.lossy_alters] == [:decimal_scale]
        @test _la803pg_type(st, "points") == "numeric(10,4)"

        @test _la803pg_migrate(st; destructive = true).outcome === :applied
        @test string(_la803pg_sql(st, "SELECT points::text AS p FROM \"$(_LA803PG_TABLE)\";").p[1]) == "1.23"
        rec = _la803pg_sql(st, "SELECT is_destructive FROM pormg_migrations WHERE name = '$(_LA803PG_NAME)' ORDER BY id DESC LIMIT 1;")
        @test rec.is_destructive[1] == true
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (d) text → integer: cast with a USING — applied over '42', refused over 'x' with the row counted (#828)
# Before #828 the plan had no `USING`, and PostgreSQL refused the bare ALTER even over a table whose
# values would all convert, so #803 refused it up front. The plan now casts, and the server's own
# parser (`pg_input_is_valid`) counts the values that would not parse. The bare ALTER is still run
# once by hand, as the live evidence that the `USING` is what makes the change possible.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: text → integer applies through its USING, and a value that does not parse is counted (#828)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, ' 42 ', 1, NULL), ('PRO', 2, 2.5, NULL, 2, NULL);") do st
        bare = _la803pg_err(() -> PormG.ConnectionPool.fetch(st.connections,
            "ALTER TABLE \"$(_LA803PG_TABLE)\" ALTER COLUMN note TYPE integer;"))
        @test bare !== nothing && occursin("cannot be cast automatically", sprint(showerror, bare))

        sink = _la803pg_plan!(st, _la803pg_models(note = "Models.IntegerField(null = true)"))
        @test [f.kind for f in sink] == [:text_cast]
        @test only(PormG.Migrations.dry_run(st.connections, st).lossy_alters).rows == 0
        @test _la803pg_migrate(st).outcome === :applied
        @test _la803pg_type(st, "note") == "integer"
        @test sort(collect(skipmissing(_la803pg_sql(st, "SELECT note FROM \"$(_LA803PG_TABLE)\";").note))) == [42]
    end
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, '42', 1, NULL), ('PRO', 2, 2.5, 'x', 2, NULL), " *
                                    "('ALO', 3, 3.5, '99999999999', 3, NULL);") do st
        _la803pg_plan!(st, _la803pg_models(note = "Models.IntegerField(null = true)"))
        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).rows == 2   # 'x' does not parse; 99999999999 overflows
        @test _la803pg_type(st, "note") == "text"
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (n) The pre-16 grammar fallback agrees with the server's parser (#828)
# `pg_input_is_valid` is PostgreSQL 16+, so an older server counts with an anchored regex per target
# type. Both predicates run here, on this server, over the same values: the fallback must count what
# the parser counts. Only the counting SQL runs — no plan, no ALTER.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: the pre-16 text_cast fallback counts what pg_input_is_valid counts (#828)" begin
    values = ["42", " -7 ", "4.2", "x", "99999999999", "1e3", "NaN", "t", "YES", "of", "o", "maybe",
              "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11", "{a0eebc999c0b4ef8bb6d6bb9bd380a11}", "a0eebc99", "123.456"]
    rows = join(("('SEN', 1, 1.5, '$(v)', 1, NULL)" for v in values), ", ")
    _la803pg_case(_LA803PG_INSERT * rows * ";") do st
        for type in ("INTEGER", "SMALLINT", "BIGINT", "DOUBLE PRECISION", "DECIMAL(5, 2)", "BOOLEAN", "UUID")
            f = PormG.Migrations.LossyAlter(:text_cast, _LA803PG_TABLE, "note", "TEXT", type)
            modern = PormG.Migrations._precheck_sql(st.connections, f; server_version = 160000)
            legacy = PormG.Migrations._precheck_sql(st.connections, f; server_version = 150000)
            n(q) = Int(DataFrame(PormG.ConnectionPool.fetch(st.connections, q[1], q[2])).n[1])
            @test (type, n(legacy)) == (type, n(modern))
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (e) SET NOT NULL over a NULL: refused, the column left nullable
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: SET NOT NULL over a NULL is refused (#803)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, 'x', NULL, NULL);") do st
        _la803pg_plan!(st, _la803pg_models(grid = "Models.IntegerField()"))
        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).kind === :set_not_null
        @test _la803pg_sql(st, """SELECT attnotnull FROM pg_attribute
                                 WHERE attrelid = '$(_LA803PG_TABLE)'::regclass AND attname = 'grid'""").attnotnull[1] == false
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (r) SET NOT NULL marked `handled=pre`: the database, not the count, decides (#897)
# The unit file runs this flow on SQLite, whose NOT NULL lands through a table rebuild. Here it is
# PostgreSQL's own `ALTER … SET NOT NULL`, inside the migration transaction, after the `Data (pre)`
# step. A fill that leaves a NULL makes the ALTER fail, and the rollback takes the fill with it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: SET NOT NULL marked handled=pre applies after its Data (pre) fill (#897)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, 'x', NULL, NULL), ('PRO', 1, 1.5, 'x', NULL, NULL), ('HAM', 1, 1.5, 'x', 3, NULL);") do st
        _la803pg_plan!(st, _la803pg_models(grid = "Models.IntegerField()"))
        pending = PormG.Migrations._pending_plan_path(st)
        generated = read(pending, String)
        mark(text) = replace(text, r"# pormg-lossy-alter: [^\n]*kind=set_not_null[^\n]*" => l -> l * "\thandled=pre")
        with_step(text, sql) = replace(text, r"\nend\n$" =>
            "\n# table: aaa_fill\naaa_fill = OrderedDict{String, String}(\"Data (pre): fill grid\" => \"$(sql)\")\n\nend\n")
        notnull() = _la803pg_sql(st, """SELECT attnotnull FROM pg_attribute
                                       WHERE attrelid = '$(_LA803PG_TABLE)'::regclass AND attname = 'grid'""").attnotnull[1]
        nulls() = _la803pg_sql(st, "SELECT COUNT(*) AS n FROM \"$(_LA803PG_TABLE)\" WHERE grid IS NULL").n[1]

        # A fill of one NULL of two: not refused up front, refused by the server's SET NOT NULL, and
        # rolled back — the fill's own write included, so both NULLs remain.
        write(pending, mark(with_step(generated, "UPDATE $(_LA803PG_TABLE) SET grid = 0 WHERE code = 'SEN';")))
        err = _la803pg_err(() -> _la803pg_migrate(st))
        @test err !== nothing && occursin("contains null values", sprint(showerror, err))
        @test notnull() == false
        @test nulls() == 2

        # The fill that works: counted and shown as handled, then applied.
        write(pending, mark(with_step(generated, "UPDATE $(_LA803PG_TABLE) SET grid = 0 WHERE grid IS NULL;")))
        dr = PormG.Migrations.dry_run(st.connections, st)
        @test [(f.kind, f.handled, f.rows) for f in dr.lossy_alters] == [(:set_not_null, :pre, 2)]
        @test _la803pg_migrate(st).outcome === :applied
        @test notnull() == true
        @test nulls() == 0
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (f) Fewer NUMERIC whole digits over a value that no longer fits: counted and refused
# The one pre-check whose SQL does arithmetic on the server (`round`, `power`, the NaN exclusion),
# so it is run here rather than only rendered.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: fewer NUMERIC whole digits over a value that no longer fits is refused (#803)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 123456.5, 'x', 1, NULL), ('HAM', 2, 99.994, 'y', 2, NULL);") do st
        sink = _la803pg_plan!(st, _la803pg_models(points = "Models.DecimalField(max_digits = 6, decimal_places = 4, null = true)"))
        @test [(f.kind, f.bound, f.scale) for f in sink] == [(:decimal_precision, 2, 4)]
        # 123456.5 needs six whole digits; 99.994 fits in two. One row fails.
        @test only(PormG.Migrations.dry_run(st.connections, st).lossy_alters).rows == 1
        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test _la803pg_type(st, "points") == "numeric(10,4)"
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (g) A byte bound over a longer value: counted with `octet_length`, and refused
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: a byte bound over a longer value is refused (#803)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, 'x', 1, '\\x0102030405060708'::bytea);") do st
        sink = _la803pg_plan!(st, _la803pg_models(bytes = "Models.BinaryField(max_length = 4, null = true)"))
        @test [(f.kind, f.bound) for f in sink] == [(:byte_length_check, 4)]
        @test only(PormG.Migrations.dry_run(st.connections, st).lossy_alters).rows == 1
        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (h) A castless retype beside a new CHECK: `dry_run` reports it, it does not raise
# Text → PositiveIntegerField used to add a `"c" < 0` count on the text column, which PostgreSQL
# rejects as a query, so `dry_run` raised a database error instead of describing the plan.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: text → PositiveIntegerField is reported by dry_run, not raised (#803)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, '-5', 1, NULL);") do st
        _la803pg_plan!(st, _la803pg_models(note = "Models.PositiveIntegerField(null = true)"))
        r = PormG.Migrations.dry_run(st.connections, st)
        # #828: the cast is counted ('-5' parses); the `>= 0` CHECK is the database's to enforce,
        # since the column is still text when the count runs.
        @test [(f.kind, f.rows) for f in r.lossy_alters] == [(:text_cast, 0)]
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (i) The row count runs before the migration lock, so `lock_wait` bounds it too
# Another session holds the table — the shape of a second instance mid-`ALTER`. Before #803 a
# booting instance waited on the ADVISORY lock, bounded by `lock_wait`; the count must not turn that
# into an unbounded wait on the table lock. Only the scratch table is locked, and only by this file.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: the row count waits on a held table no longer than lock_wait (#803)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, 'x', NULL, NULL);") do st
        _la803pg_plan!(st, _la803pg_models(grid = "Models.IntegerField()"))
        holder = PormG.ConnectionPool.acquire_connection(st.connections)
        try
            PormG.ConnectionPool.with_transaction(st.connections, "BEGIN;"; conn = holder)
            PormG.ConnectionPool.with_transaction(st.connections,
                "LOCK TABLE \"$(_LA803PG_TABLE)\" IN ACCESS EXCLUSIVE MODE;"; conn = holder)
            t0 = time()
            err = _la803pg_err(() -> _la803pg_migrate(st; lock_wait = 1))
            elapsed = time() - t0
            @test err !== nothing && !(err isa PormG.Migrations.MigrationPrecheckError)
            @test elapsed < 15   # ~1 s, not "until the holder commits"

            # While the count waits, its transaction's connection stays LEASED — the holder's and
            # the pre-check's, two in use. A `fetch(...; conn = leased)` used to hand it back to the
            # pool after the first statement, so another task could be given a connection with an
            # open READ ONLY transaction on it (#139's class). Measured mid-wait from another task.
            waiting = Threads.@spawn _la803pg_err(() -> _la803pg_migrate(st; lock_wait = 5))
            sleep(2)
            @test PormG.ConnectionPool._pool_in_use(st.connections) == 2
            @test fetch(waiting) !== nothing
            @test PormG.ConnectionPool._pool_in_use(st.connections) == 1   # released afterwards, once
        finally
            try; PormG.ConnectionPool.with_transaction(st.connections, "ROLLBACK;"; conn = holder); catch; end
            PormG.ConnectionPool.release_connection(st.connections, holder)
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (j) A new NOT NULL column with no default: refused over rows, applied over an empty table (#829)
# PostgreSQL's `ADD COLUMN … NOT NULL` fails on the first existing row (`contains null values`). The
# column has no `ColumnDelta`, so #803 never recorded it; now the whole table is counted first. The
# empty case is the neighbour that must NOT be refused.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: a new NOT NULL column is refused over rows, applied over none (#829)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, 'x', 1, NULL), ('PRO', 2, 2.5, 'y', 2, NULL);") do st
        sink = _la803pg_plan!(st, _la803pg_models(laps = "Models.IntegerField()"))
        @test [(f.kind, f.column) for f in sink] == [(:add_not_null, "laps")]
        @test only(PormG.Migrations.dry_run(st.connections, st).lossy_alters).rows == 2
        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).rows == 2
        # Nothing was written: the column is not there.
        @test isempty(_la803pg_sql(st, """
            SELECT 1 FROM pg_attribute WHERE attrelid = '$(_LA803PG_TABLE)'::regclass
               AND attname = 'laps' AND NOT attisdropped"""))

        # Emptied, the same plan applies and the column is NOT NULL.
        PormG.ConnectionPool.fetch(st.connections, "DELETE FROM \"$(_LA803PG_TABLE)\";")
        @test _la803pg_migrate(st).outcome === :applied
        @test _la803pg_sql(st, """
            SELECT attnotnull FROM pg_attribute WHERE attrelid = '$(_LA803PG_TABLE)'::regclass
               AND attname = 'laps'""").attnotnull == [true]
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (k) `unique = true` over duplicate values: counted, refused, then applied (#830)
# PostgreSQL's `ADD UNIQUE` fails on the duplicates; NULLs are distinct and are not counted.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: unique = true over duplicates is refused, then applies (#830)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, 'x', 1, NULL), ('SEN', 2, 2.5, 'y', 2, NULL), " *
                                    "(NULL, 3, 3.5, 'z', 3, NULL), (NULL, 4, 4.5, 'w', 4, NULL);") do st
        models = _la803pg_models(code = "Models.CharField(max_length = 20, null = true, unique = true)")
        sink = _la803pg_plan!(st, models)
        @test [(f.kind, f.column) for f in sink] == [(:add_unique, "code")]
        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).rows == 2
        PormG.ConnectionPool.fetch(st.connections, "UPDATE \"$(_LA803PG_TABLE)\" SET code = 'PRO' WHERE big = 2;")
        @test _la803pg_migrate(st).outcome === :applied
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (l) A foreign key added over an orphan row: counted against the parent, refused, then applied (#830)
# Self-referencing, so the parent is the scratch table itself and nothing else in the fixture is
# planned. It starts as `db_constraint = false` (a plain column, no constraint) and becomes a key.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: a foreign key over an orphan row is refused, then applies (#830)" begin
    _la803pg_case("") do st
        fk(c) = "Models.ForeignKey(\"Pormg_test_lossy803\", pk_field = \"id\", null = true, db_constraint = $c)"
        _la803pg_plan!(st, _la803pg_models(parent = fk(false)))
        @test _la803pg_migrate(st).outcome === :applied
        PormG.ConnectionPool.fetch(st.connections, _LA803PG_INSERT * "('SEN', 1, 1.5, 'x', 1, NULL), ('PRO', 2, 2.5, 'y', 2, NULL);")
        PormG.ConnectionPool.fetch(st.connections, "UPDATE \"$(_LA803PG_TABLE)\" SET parent = id + 1000 WHERE big = 2;")

        sink = _la803pg_plan!(st, _la803pg_models(parent = fk(true)))
        @test [(f.kind, f.column, f.references) for f in sink] == [(:add_foreign_key, "parent", (_LA803PG_TABLE, "id"))]
        err = _la803pg_err(() -> _la803pg_migrate(st))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).rows == 1
        PormG.ConnectionPool.fetch(st.connections, "UPDATE \"$(_LA803PG_TABLE)\" SET parent = NULL WHERE big = 2;")
        @test _la803pg_migrate(st).outcome === :applied
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (m) A CheckConstraint over a failing row: the condition is evaluated by the server, inside the
# pre-check's READ ONLY transaction (#830)
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: a CheckConstraint over a failing row is refused, then applies (#830)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, 'x', -1, NULL), ('PRO', 2, 2.5, 'y', NULL, NULL);") do st
        models = _la803pg_models(constraints = "[Models.CheckConstraint(condition = \"grid >= 0\", name = \"pormg_test_lossy803_grid_ck\")]")
        sink = _la803pg_plan!(st, models)
        @test [f.kind for f in sink] == [:add_check]
        err = _la803pg_err(() -> _la803pg_migrate(st))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).rows == 1   # the NULL passes a CHECK
        PormG.ConnectionPool.fetch(st.connections, "UPDATE \"$(_LA803PG_TABLE)\" SET grid = 0 WHERE grid < 0;")
        @test _la803pg_migrate(st).outcome === :applied
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (m2) A partial UniqueConstraint: its duplicates are counted among the rows its condition matches,
# with the condition evaluated by the server (#934)
# SEN twice where `grid >= 0` — counted; PRO twice where it is negative — outside the index, so not.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: a partial UniqueConstraint over duplicates is counted under its condition (#934)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, 'x', 1, NULL), ('SEN', 2, 2.5, 'y', 2, NULL), " *
                                    "('PRO', 3, 3.5, 'z', -1, NULL), ('PRO', 4, 4.5, 'w', -2, NULL);") do st
        models = _la803pg_models(constraints = "[Models.UniqueConstraint(fields = (\"code\",), condition = \"grid >= 0\", " *
                                               "name = \"pormg_test_lossy803_code_uq\")]")
        sink = _la803pg_plan!(st, models)
        @test [(f.kind, f.condition) for f in sink] == [(:add_composite_unique, "grid >= 0")]
        err = _la803pg_err(() -> _la803pg_migrate(st))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).rows == 2
        PormG.ConnectionPool.fetch(st.connections, "UPDATE \"$(_LA803PG_TABLE)\" SET grid = -5 WHERE big = 2;")
        @test _la803pg_migrate(st).outcome === :applied
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (o) A castless retype of a column with a DEFAULT applies, and carries the declared default (#828)
# `TYPE … USING` converts the values but casts the DEFAULT with an assignment cast, which a castless
# pair does not have: with the old `'0'` default left in place the ALTER fails on every table. The
# plan drops it first and sets the declared default after.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: a text column with a DEFAULT retypes to integer and keeps the declared default (#828)" begin
    _la803pg_case("") do st
        _la803pg_plan!(st, _la803pg_models(note = "Models.TextField(null = true, default = \"0\")"))
        @test _la803pg_migrate(st).outcome === :applied
        PormG.ConnectionPool.fetch(st.connections, _LA803PG_INSERT * "('SEN', 1, 1.5, '7', 1, NULL);")

        sink = _la803pg_plan!(st, _la803pg_models(note = "Models.IntegerField(null = true, default = 5)"))
        @test [f.kind for f in sink] == [:text_cast]
        @test _la803pg_migrate(st).outcome === :applied
        @test _la803pg_type(st, "note") == "integer"
        @test _la803pg_sql(st, "SELECT note FROM \"$(_LA803PG_TABLE)\";").note == [7]
        @test _la803pg_sql(st, """
            SELECT pg_get_expr(d.adbin, d.adrelid) AS d FROM pg_attrdef d
              JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
             WHERE d.adrelid = '$(_LA803PG_TABLE)'::regclass AND a.attname = 'note'""").d == ["5"]
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (p) text ↔ inet (#28)
# text → inet casts with a `USING`, and the server's own parser counts a value that is no address,
# as for any other text cast. The way back must write what `inet` PRINTS — `abbrev` — not the
# assignment cast's `10.0.0.1/32`: SQLite, which already stores the printed text, would otherwise
# hold a different string for the same row.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: text ↔ inet retypes through USING, and the way back keeps the printed text (#28)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, '10.0.0.1', 1, NULL), ('PRO', 2, 2.5, NULL, 2, NULL);") do st
        sink = _la803pg_plan!(st, _la803pg_models(note = "Models.GenericIPAddressField(null = true)"))
        @test [f.kind for f in sink] == [:text_cast]
        @test only(PormG.Migrations.dry_run(st.connections, st).lossy_alters).rows == 0
        @test _la803pg_migrate(st).outcome === :applied
        @test _la803pg_type(st, "note") == "inet"

        sink = _la803pg_plan!(st, _la803pg_models(note = "Models.TextField(null = true)"))
        @test isempty(sink)
        @test _la803pg_migrate(st).outcome === :applied
        @test _la803pg_type(st, "note") == "text"
        @test collect(skipmissing(_la803pg_sql(st, "SELECT note FROM \"$(_LA803PG_TABLE)\";").note)) == ["10.0.0.1"]
    end
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, '10.0.0.1', 1, NULL), ('PRO', 2, 2.5, 'pit-wall', 2, NULL);") do st
        _la803pg_plan!(st, _la803pg_models(note = "Models.GenericIPAddressField(null = true)"))
        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).rows == 1
        @test _la803pg_type(st, "note") == "text"
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (q) inet → cidr (#905)
# A host is its own network (`/32`, `/128`) and converts unchanged, so a column of hosts applies with
# the finding counted at 0. An address with bits right of its mask is counted and refused: the
# assignment cast — the bare ALTER, run once by hand below — would zero those bits silently, and the
# plan's `USING` (through text) is refused by `cidr`'s parser instead.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: inet → cidr counts the addresses with host bits, and refuses them (#905)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, '10.0.0.1', 1, NULL), ('PRO', 2, 2.5, '2001:db8::1', 2, NULL), " *
                  "('ALO', 3, 3.5, NULL, 3, NULL);") do st
        _la803pg_plan!(st, _la803pg_models(note = "Models.GenericIPAddressField(null = true)"))
        @test _la803pg_migrate(st).outcome === :applied

        sink = _la803pg_plan!(st, _la803pg_models(note = "Models.CIDRField(null = true)"))
        @test [f.kind for f in sink] == [:host_bits]
        @test only(PormG.Migrations.dry_run(st.connections, st).lossy_alters).rows == 0
        @test _la803pg_migrate(st).outcome === :applied
        @test _la803pg_type(st, "note") == "cidr"
        @test collect(skipmissing(_la803pg_sql(st, "SELECT CAST(note AS text) AS v FROM \"$(_LA803PG_TABLE)\" ORDER BY code;").v)) ==
              ["2001:db8::1/128", "10.0.0.1/32"]
    end
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, '10.0.0.1/24', 1, NULL), ('PRO', 2, 2.5, '10.0.0.0/24', 2, NULL), " *
                  "('ALO', 3, 3.5, '2001:db8::1/64', 3, NULL), ('HAM', 4, 4.5, '2001:db8::/64', 4, NULL);") do st
        _la803pg_plan!(st, _la803pg_models(note = "Models.GenericIPAddressField(null = true)"))
        @test _la803pg_migrate(st).outcome === :applied

        _la803pg_plan!(st, _la803pg_models(note = "Models.CIDRField(null = true)"))
        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).kind === :host_bits && only(err.findings).rows == 2
        @test _la803pg_type(st, "note") == "inet"
        note_of(code) = _la803pg_sql(st, "SELECT CAST(note AS text) AS v FROM \"$(_LA803PG_TABLE)\" WHERE code = '$code';").v[1]
        @test note_of("SEN") == "10.0.0.1/24"

        # The plan's statement itself refuses the row a count could miss (one written after it)…
        alter = "ALTER TABLE \"$(_LA803PG_TABLE)\" ALTER COLUMN note TYPE cidr"
        @test _la803pg_err(() -> PormG.ConnectionPool.fetch(st.connections, alter * " USING CAST(CAST(note AS text) AS cidr);")) !== nothing
        @test _la803pg_type(st, "note") == "inet"
        # …where the bare ALTER — what the plan was before #905 — applies and zeroes the host bits.
        PormG.ConnectionPool.fetch(st.connections, alter * ";")
        @test _la803pg_type(st, "note") == "cidr"
        @test note_of("SEN") == "10.0.0.0/24" && note_of("ALO") == "2001:db8::/64"
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# (s) Array columns (#28)
# text holding array literals → `integer[]` casts with a `USING`, and a value that is no integer array
# is counted by the server's own parser. integer[] → bigint[] only widens: a plain ALTER, no finding.
# bigint[] → integer[] converts through text, so an element past the integer range is counted and
# refused rather than failing inside the ALTER.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: array retypes cast, widen, or count what no longer fits (#28)" begin
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, '{1,2}', 1, NULL), ('PRO', 2, 2.5, '{}', 2, NULL), " *
                  "('ALO', 3, 3.5, NULL, 3, NULL);") do st
        sink = _la803pg_plan!(st, _la803pg_models(note = "Models.ArrayField(Models.IntegerField(), null = true)"))
        @test [f.kind for f in sink] == [:text_cast]
        @test only(PormG.Migrations.dry_run(st.connections, st).lossy_alters).rows == 0
        @test _la803pg_migrate(st).outcome === :applied
        @test _la803pg_type(st, "note") == "integer[]"

        # Widening: nothing to count, and the values are untouched.
        sink = _la803pg_plan!(st, _la803pg_models(note = "Models.ArrayField(Models.BigIntegerField(), null = true)"))
        @test isempty(sink)
        @test _la803pg_migrate(st).outcome === :applied
        @test _la803pg_type(st, "note") == "bigint[]"

        # Narrowing back: an element past the integer range is counted, and the plan refused.
        PormG.ConnectionPool.fetch(st.connections, "UPDATE \"$(_LA803PG_TABLE)\" SET note = '{1,9999999999}' WHERE code = 'PRO';")
        sink = _la803pg_plan!(st, _la803pg_models(note = "Models.ArrayField(Models.IntegerField(), null = true)"))
        @test [f.kind for f in sink] == [:text_cast]
        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).rows == 1
        @test _la803pg_type(st, "note") == "bigint[]"
        # With the row fixed, the same plan applies through its `USING`.
        PormG.ConnectionPool.fetch(st.connections, "UPDATE \"$(_LA803PG_TABLE)\" SET note = '{1,2}' WHERE code = 'PRO';")
        @test _la803pg_migrate(st).outcome === :applied
        @test _la803pg_type(st, "note") == "integer[]"
    end
    _la803pg_case(_LA803PG_INSERT * "('SEN', 1, 1.5, '{1,2}', 1, NULL), ('PRO', 2, 2.5, 'pit-wall', 2, NULL);") do st
        _la803pg_plan!(st, _la803pg_models(note = "Models.ArrayField(Models.IntegerField(), null = true)"))
        err = _la803pg_err(() -> _la803pg_migrate(st; destructive = true))
        @test err isa PormG.Migrations.MigrationPrecheckError
        @test err !== nothing && only(err.findings).rows == 1
        @test _la803pg_type(st, "note") == "text"
    end
end

end # only_on(:postgres)
