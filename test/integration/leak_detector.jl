# ── The leak detector (#1946) ─────────────────────────────────────────────────────────────────────
# An integration file leaves the database as it found it (test-writing rules). When one does not, a later
# file fails for no reason of its own, and the cause is found by bisecting by hand: #1933 (the F1 tables
# left empty) took 76 single-file runs per engine, and #1935, #1937 and #1938/#1939 were the same defect.
#
# `runtests.jl` includes each file through `checked_include`, which takes the database's state before and
# after the file and fails, naming the file, on any difference the file was not allowed to make:
#
#   - the row count of every table the catalog lists: the F1 tables, the scratch models' tables, the join
#     tables PormG builds for a many-to-many field, and PormG's own bookkeeping, and
#   - the tables and views themselves (`pg_class` in the current schema on PostgreSQL,
#     `information_schema.TABLES` on MySQL, `sqlite_master` on SQLite).
#
# A difference a file makes on purpose is listed, with its reason, in `leak_allowlist.jl`; an entry the run
# no longer needs fails too (`check_leak_allowlist`), so the list stays true. On MySQL the tables'
# `AUTO_INCREMENT` counters are recorded as well (#1937) and printed when they move, never failed.
#
# Cheap by design: one catalog query and one UNION ALL of `COUNT(*)`s per snapshot, two snapshots per file.
# The time they take is summed and printed at the end of the run.
#
# A file run on its own (not through `runtests.jl`) is not checked: #1936's empty-fixture guard in
# `common_setup.jl` covers that path.

include("leak_allowlist.jl")

const _LEAK_KINDS = (:rows, :table_added, :table_removed, :view_added, :view_removed, :any)

# The allowlist is checked when it loads: an engine or a kind spelled wrong would match nothing and never be
# judged stale, so it would sit in the list doing nothing.
for e in LEAK_ALLOWLIST
    all(in(ENGINE_KEYS), e.engines) ||
        error("leak_allowlist.jl: $(e.file): engines $(e.engines) must be among $(ENGINE_KEYS)")
    e.kind in _LEAK_KINDS || error("leak_allowlist.jl: $(e.file): kind $(e.kind) must be one of $(_LEAK_KINDS)")
    isempty(strip(e.reason)) && error("leak_allowlist.jl: $(e.file): every entry says why")
end

# One snapshot of the database: table → rows, the catalog's objects, and (MySQL) table → AUTO_INCREMENT.
struct LeakSnapshot
    counts::Dict{String,Int}
    objects::Set{Tuple{Symbol,String}}
    auto_increment::Dict{String,Int}
end

# A difference between two snapshots, in the vocabulary of the allowlist.
struct LeakDifference
    kind::Symbol      # :rows, :table_added, :table_removed, :view_added, :view_removed
    object::String    # the table or view
    text::String      # what the failure says, after the file's name
end

const LEAK_FILES_RUN = String[]                          # files `checked_include` finished, in order
const LEAK_FILES_UNJUDGED = Set{String}()                # files whose include raised, or whose state was not read
const LEAK_ALLOWED_SEEN = Set{Tuple{String,Symbol,String}}()   # (file, kind, object) entries that absorbed a difference
const LEAK_AUTO_INCREMENT_NOTES = String[]               # MySQL counters that moved (recorded, not failed)
const LEAK_COST = Ref(0.0)                               # seconds spent taking snapshots
const LEAK_SNAPSHOTS = Ref(0)

_leak_pool() = PormG.config[PORMG_DB_FOLDER].connections

const _LEAK_CATALOG_SQL = (
    postgres = "SELECT c.relname::text AS name, c.relkind::text AS kind FROM pg_catalog.pg_class c " *
               "JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace " *
               "WHERE n.nspname = current_schema() AND c.relkind IN ('r', 'p', 'v', 'm')",
    sqlite = "SELECT name, type AS kind FROM sqlite_master WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%'",
    mysql = "SELECT TABLE_NAME AS name, TABLE_TYPE AS kind FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()",
)

# A catalog kind as the allowlist names it: a table, or a view (a materialized view counts as a view).
_leak_object_kind(kind::AbstractString)::Symbol =
    kind in ("r", "p", "table", "BASE TABLE") ? :table :
    kind in ("v", "m", "view", "VIEW", "SYSTEM VIEW") ? :view :
    error("leak detector: catalog kind $(repr(kind)) is neither a table nor a view")

function _leak_catalog(pool)::Set{Tuple{Symbol,String}}
    sql = by_engine(pool; postgres = _LEAK_CATALOG_SQL.postgres, sqlite = _LEAK_CATALOG_SQL.sqlite,
                          mysql = _LEAK_CATALOG_SQL.mysql)
    rows = DataFrame(PormG.ConnectionPool.fetch(pool, sql))
    return Set{Tuple{Symbol,String}}((_leak_object_kind(String(k)), String(n)) for (n, k) in zip(rows.name, rows.kind))
end

# Every table's rows in one statement (one round trip), each row tagged by the table's index rather than its
# name, so no name is written into a string literal. Exact `COUNT(*)`: an estimate would miss a one-row delete.
# Most of the cost is InnoDB scanning `lap_times` (589k rows, ~0.18 s on MySQL); the other engines answer in ms.
function _leak_counts(pool, tables::Vector{String})::Dict{String,Int}
    isempty(tables) && return Dict{String,Int}()
    sql = join(["SELECT $(i) AS i, COUNT(*) AS n FROM \"$(replace(t, "\"" => "\"\""))\"" for (i, t) in enumerate(tables)],
               " UNION ALL ")
    rows = DataFrame(PormG.ConnectionPool.fetch(pool, engine_sql(sql; conn = pool)))
    return Dict{String,Int}(tables[Int(i)] => Int(n) for (i, n) in zip(rows.i, rows.n))
end

# MySQL's counters, read past the statistics cache: `information_schema_stats_expiry` keeps them for a day by
# default, so a plain read reports a value from an earlier run. The variable cannot be set by a `SET_VAR` hint
# (tried: the counters then moved only where a table was recreated), so it is set for the session and read in
# one transaction, which pins the statements to one connection, and set back before the connection returns
# to the pool.
function _leak_auto_increment(pool)::Dict{String,Int}
    by_engine(pool; postgres = false, sqlite = false, mysql = true) || return Dict{String,Int}()
    result = PormG.run_in_transaction(PORMG_DB_FOLDER) do
        PormG.ConnectionPool.fetch(pool, "SET SESSION information_schema_stats_expiry = 0")
        try
            PormG.ConnectionPool.fetch(pool,
                "SELECT TABLE_NAME AS name, AUTO_INCREMENT AS ai FROM information_schema.TABLES " *
                "WHERE TABLE_SCHEMA = DATABASE() AND AUTO_INCREMENT IS NOT NULL")
        finally
            PormG.ConnectionPool.fetch(pool, "SET SESSION information_schema_stats_expiry = DEFAULT")
        end
    end
    rows = DataFrame(result)
    return Dict{String,Int}(String(n) => Int(a) for (n, a) in zip(rows.name, rows.ai))
end

function leak_snapshot(pool = _leak_pool())::LeakSnapshot
    t = @elapsed begin
        objects = _leak_catalog(pool)
        tables = sort!([name for (kind, name) in objects if kind === :table])
        counts = _leak_counts(pool, tables)
        ai = _leak_auto_increment(pool)
    end
    LEAK_COST[] += t
    LEAK_SNAPSHOTS[] += 1
    return LeakSnapshot(counts, objects, ai)
end

function leak_differences(before::LeakSnapshot, after::LeakSnapshot)::Vector{LeakDifference}
    out = LeakDifference[]
    for (kind, name) in sort!(collect(setdiff(after.objects, before.objects)))
        push!(out, LeakDifference(kind === :table ? :table_added : :view_added, name,
                                  "left $(kind) `$(name)` behind"))
    end
    for (kind, name) in sort!(collect(setdiff(before.objects, after.objects)))
        push!(out, LeakDifference(kind === :table ? :table_removed : :view_removed, name,
                                  "dropped $(kind) `$(name)`, which was there before it"))
    end
    for t in sort!(collect(intersect(keys(before.counts), keys(after.counts))))
        b, a = before.counts[t], after.counts[t]
        b == a || push!(out, LeakDifference(:rows, t, "changed `$(t)` from $(b) to $(a) rows"))
    end
    return out
end

# Whether the allowlist absorbs `d` for `file` on `engine`. Records every entry that matches, so two
# overlapping entries are both judged needed.
function _leak_allowed!(file::String, engine::Symbol, d::LeakDifference)::Bool
    allowed = false
    for e in LEAK_ALLOWLIST
        e.file == file && engine in e.engines || continue
        (e.kind === :any || e.kind === d.kind) || continue
        (e.object == "*" || e.object == d.object) || continue
        push!(LEAK_ALLOWED_SEEN, (file, e.kind, e.object))
        allowed = true
    end
    return allowed
end

# A snapshot that cannot be taken fails the check for the file, never passes it: a safety check that
# cannot run stops the step it guards. The file is then not judged by the stale-entry check either.
function _leak_try_snapshot(file::String, when::String)::Union{Nothing,LeakSnapshot}
    try
        return leak_snapshot()
    catch e
        e isa InterruptException && rethrow()
        @error "leak detector: could not read the database $(when) $(file)" exception = (e, catch_backtrace())
        # What it tests: that the detector could read the database around `file`.
        # Why it matters: a check that cannot run must fail, or the file would pass unchecked.
        @testset "leak detector: database state $(when) $(file)" begin
            @test "$(file): the leak detector could not read the database $(when) it" == ""
        end
        return nothing
    end
end

"""
    checked_include(file)

Include the integration test `file` (relative to `test/integration`, or absolute) and fail, naming it, when
the tables' row counts or the catalog's tables and views differ after it in a way `leak_allowlist.jl` does
not allow (#1946).
"""
function checked_include(file::String)
    name = basename(file)
    before = _leak_try_snapshot(name, "before")
    finished = false
    try
        include(isabspath(file) ? file : joinpath(@__DIR__, file))
        finished = true
    finally
        after = _leak_try_snapshot(name, "after")
        (finished && before !== nothing && after !== nothing) || push!(LEAK_FILES_UNJUDGED, name)
        if before !== nothing && after !== nothing
            engine = engine_key(_leak_pool())
            leaks = [d.text for d in leak_differences(before, after) if !_leak_allowed!(name, engine, d)]
            # What it tests: the database after `file` holds the rows, tables and views it held before, apart
            #   from the differences `leak_allowlist.jl` lists for the file on this engine.
            # Why it matters: a leak fails the next file for no reason of its own (#1933, #1935, #1937).
            @testset "leaves the database as it found it: $(name)" begin
                @test leaks == String[]
            end
            isempty(leaks) || @error "$(name) $(join(leaks, "; "))"
            for t in sort!(collect(keys(after.auto_increment)))
                a = after.auto_increment[t]
                b = get(before.auto_increment, t, a)
                b == a || push!(LEAK_AUTO_INCREMENT_NOTES, "$(name): `$(t)` AUTO_INCREMENT $(b) → $(a)")
            end
        end
        push!(LEAK_FILES_RUN, name)
    end
    return nothing
end

"""
    check_leak_allowlist()

Fail on each `leak_allowlist.jl` entry for this engine that the run did not need: its file ran to the end
and made no difference the entry allows, or `runtests.jl` no longer includes the file. A file that raised
part-way, or whose state could not be read, is not judged, and neither is an entry marked `optional`. Prints
the detector's cost and MySQL's counters that moved.
"""
function check_leak_allowlist()
    engine = engine_key(_leak_pool())
    stale = String[]
    for e in LEAK_ALLOWLIST
        engine in e.engines || continue
        e.file in LEAK_FILES_UNJUDGED && continue
        if !(e.file in LEAK_FILES_RUN)
            push!(stale, "$(e.file) ($(e.kind) $(e.object)): runtests.jl did not include the file")
        elseif !e.optional && !((e.file, e.kind, e.object) in LEAK_ALLOWED_SEEN)
            push!(stale, "$(e.file) ($(e.kind) $(e.object)): the file made no such difference on $(engine)")
        end
    end
    # What it tests: every allowlist entry for this engine absorbed a difference in this run.
    # Why it matters: an entry a fixed file no longer needs would hide the next leak of the same kind.
    @testset "leak allowlist entries are all needed ($(engine))" begin
        @test stale == String[]
    end
    isempty(stale) || @error "leak allowlist: entries this run did not need" stale
    println("Leak detector (#1946): $(LEAK_SNAPSHOTS[]) snapshots of $(PORMG_DB_FOLDER) in ",
            round(LEAK_COST[]; digits = 2), " s over $(length(LEAK_FILES_RUN)) files")
    for note in LEAK_AUTO_INCREMENT_NOTES
        println("  recorded (not failed): ", note)
    end
    return nothing
end
