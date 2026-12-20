# The containers entry of the juliac --trim fixture app (#1971): typed rows and the containers an application keeps them
# in instead of a `DataFrame` (`tools/containers.jl`): the rows, a `NamedTuple` read, `Tables.columntable` and a
# `StructArray`, each read and each bulk-written and read back; then a keyless table's unfiltered delete. Its run directory is seeded by `prep.jl`, then
# `prep_tables.jl`.
#   JIT:  julia --project=test/trim test/trim/tables.jl <run dir>
#   exe:  <build dir>/tables <run dir>
using TrimF1, PormG, SQLite, Dates, Tables, StructArrays
include("steps.jl")
include(joinpath("tools", "containers.jl"))
# The roots a trimmed build needs (the render's run-time re-entries, upstream's), a no-op under the JIT (#1599).
PormG.trim_entrypoints(PormG.ConnectionPool.SQLiteConnectionPool)

function (@main)(args::Vector{String})::Cint
    t0 = time_ns()
    dir = start_step(args)
    boot_step(dir) || return Cint(1)
    # Every step runs, so one build reports each container (#1971); the exit code is the first step that failed.
    code = Cint(0)
    rows_step() || (code == 0 && (code = Cint(70)))
    namedtuple_step() || (code == 0 && (code = Cint(71)))
    columntable_step() || (code == 0 && (code = Cint(72)))
    structarray_step() || (code == 0 && (code = Cint(73)))
    bulk_containers_step() || (code == 0 && (code = Cint(74)))
    keyless_delete_step() || (code == 0 && (code = Cint(75)))
    elapsed_step(t0)
    return code
end
