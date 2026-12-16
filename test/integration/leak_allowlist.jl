# ── The leak detector's reviewed allowlist (#1946) ───────────────────────────────────────────────
# Each entry is a difference one file makes to the database ON PURPOSE, on the engines listed, with the
# reason. `checked_include` (leak_detector.jl) fails on any difference a file makes that no entry here
# allows, and `check_leak_allowlist` fails on an entry the run did not need, so the list stays exact:
# a file that stops making the difference takes its entry out in the same change.
#
# `kind` is :rows (a table's row count changed), :table_added, :table_removed, :view_added, :view_removed,
# or :any (every difference: the migration bootstrap only). `object` is the table or view, or "*" for every
# object of that kind. `optional = true` exempts an entry from the stale check, for the two setup phases
# only: whether they change anything depends on the state the previous run left, not on the file.
#
# Never add an entry to make a run green: a file that leaves a table, a view or changed rows behind is
# fixed where it leaks (drop_scratch_tables!, drop_scratch_views!, deleting the rows it wrote).

const _ALL_ENGINES = (:postgres, :sqlite, :mysql)

const LEAK_ALLOWLIST = [
    # Phase 0 builds the schema from empty: it drops every table and view the database holds, migrates the
    # models, and leaves the F1 data to test_database_setup.jl.
    (file = "test_migration_bootstrap.jl", engines = _ALL_ENGINES, kind = :any, object = "*", optional = true,
     reason = "rebuilds the schema from an empty database (Phase 0)"),
    # Phase 1 seeds the fixture every later file reads.
    (file = "test_database_setup.jl", engines = _ALL_ENGINES, kind = :rows, object = "*", optional = true,
     reason = "clears the F1 tables and seeds the fixture every later file reads (Phase 1)"),
]
