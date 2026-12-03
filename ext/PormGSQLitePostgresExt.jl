# PormG ↔ SQLite + Postgres.jl: a combination extension with no run-time code (#1853).
#
# PormG's design is PostgreSQL in production and SQLite in development and tests, so an application can
# load both drivers in one process. Each driver extension compiles its paths in its own workload, after
# its own driver has loaded (#1732). The second driver's dependencies then add methods to generics those
# paths call with arguments inference cannot name (DataDecimals' `UInt256` conversions, WeakRefStrings'
# `convert`, ConcurrentUtilities' `assert_havelock`, …), which invalidates what the first extension
# compiled. Every first read in such a process recompiled the build and read chains: 26–29 s with SQLite +
# Postgres.jl, against 1.4 s with SQLite alone (#1853's audit: 45 invalidation trees, no single cause).
#
# Julia loads this extension once SQLite and Postgres.jl are both loaded, so its workload compiles after
# both, against the final method table, and this image holds the result. It re-runs the two existing
# workloads, not a copy of them: the SQLite one executes real statements on a temp file
# (`PormG._sqlite_executed_workload`, the reads and the bulk writes #1825 measured), and the PostgreSQL one
# renders Postgres.jl's terminals on an offline key (`PormG._offline_postgres_workload`). Both single-driver
# extensions are loaded in this extension's precompile process, so the statements reach SQLite through
# `PormGSQLiteExt`'s `backend_*` methods. Their own workloads stay: with one driver they remain what is used.
#
# Not covered, measured in #1853:
#   * One load order: `using PormG`, then Postgres.jl, then SQLite. There the query build's nodes still have
#     no valid native code after this extension loads, and the first read compiles them again. PormG loaded
#     last, or SQLite loaded before Postgres.jl, is covered (test/unit/test_precompile_hints.jl checks all four
#     orders and records this one as broken).
#   * A driver loaded AFTER this extension (LibPQ or MySQL.jl beside these two) can invalidate its code again.
#   * A pair other than SQLite + Postgres.jl has no combination image. This pair is the one PormG's design
#     names (Postgres.jl in production, SQLite in tests). SQLite + LibPQ still pays 14–17 s on a first read
#     and 20 s on a first `bulk_update`; a second combination would cost about as much as this one, the
#     SQLite workload again plus `PormGLibPQExt`'s offline workload.
#   * A typed read (`list(T)`) still infers Postgres.jl's decoding arm for the caller's row type, about 0.1 s
#     on the first call. That is new code for a type no workload can know, not a recompilation.
#
# Cost: this image adds about 57 s to a precompile that loads both drivers (294 → 351 s with SQLite and
# Postgres.jl, 477 → 538 s with every driver, measured in #1853).

module PormGSQLitePostgresExt

using PormG
import SQLite, Postgres

# As in the driver extensions: the module name too, for PrecompileTools' floor (#574).
using PrecompileTools: PrecompileTools, @setup_workload, @compile_workload

# One submodule per workload: each defines the same four models and their model set, and its `finally`
# leaves its module inert (`PormGSQLiteExt._PrecompileModels` has the why of a submodule).
module _SQLiteModels
end
module _PostgresModels
end

@setup_workload begin
  @compile_workload begin
    PormG._sqlite_executed_workload(_SQLiteModels)
    PormG._offline_postgres_workload(_PostgresModels, "__pormg_precompile_sqlite_postgres", :postgres)
  end
end

end # module PormGSQLitePostgresExt
