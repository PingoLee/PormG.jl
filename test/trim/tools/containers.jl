# The containers an application keeps typed rows in instead of a `DataFrame` (#1971): the rows themselves, a
# `NamedTuple` read, a column table (`Tables.columntable`) and a `StructArray`, each read from the F1 results and each
# bulk-written into `ResultCopy` and read back. A `DataFrame` keeps its columns as `AbstractVector`, so every column
# access is decided at run time, which a trimmed build cannot follow; these containers keep the element types.
# Included by `../tables.jl` only, after `../steps.jl`: StructArrays is a dependency of this fixture, never of PormG.
import Tables
import StructArrays
using StructArrays: StructArray

# Pasted from `M.Result.objects.filter("raceid__year" => 2008).list(show_query = :struct)` on SQLite (#1632).
struct ResultRow
    resultid::Int64  # IDField
    raceid::Int64    # ForeignKey
    driverid::Int64  # ForeignKey
    position::Int64  # IntegerField
end

# The same columns as a `NamedTuple` row type: `list` takes either (#1352), and a `Vector` of them is a Tables.jl row
# table as it is.
const ResultNT = @NamedTuple{resultid::Int64, raceid::Int64, driverid::Int64, position::Int64}

# What a bulk write sends: a result without its key, which `ResultCopy`'s `IDField` gives.
const CopyNT = @NamedTuple{raceid::Int64, driverid::Int64, position::Int64}

# The same columns as a struct, for a `StructArray` of a struct (a `Vector` of one is not a Tables.jl table: `bulk_insert`
# refuses it under the JIT too, so a struct's rows are written through `StructArray(rows)`).
struct CopyIn
    raceid::Int64
    driverid::Int64
    position::Int64
end

# Pasted from `M.ResultCopy.objects.list(show_query = :struct)` on SQLite.
struct ResultCopyRow
    resultid::Int64  # IDField
    raceid::Int64    # IntegerField
    driverid::Int64  # IntegerField
    position::Int64  # IntegerField
end

results_2008()::Vector{ResultRow} =
    M.Result.objects.filter("raceid__year" => 2008).order_by("resultid").list(ResultRow)

# 1. Rows (exit code 70): the 2008 results as `Vector{ResultRow}`; `prep_tables.jl` seeds six.
function rows_step()::Bool
    try
        rows = results_2008()
        # Filtered and sorted as any Julia vector: the winners, and the rows by driver from the last to the first (the read
        # is in driver order, so a sort that kept its input would not pass).
        winners = filter(r -> r.position == 1, rows)
        by_driver = sort(rows; by = r -> r.driverid, rev = true)
        say("rows", string("list(ResultRow) ", length(rows), " rows; positions ", join(string.(r.position for r in rows), ", "),
                           "; ", length(winners), " winners; driver ids descending ", join(string.(r.driverid for r in by_driver), ", ")))
        return length(rows) == 6 && sort!([r.position for r in rows]) == [1, 1, 2, 3, 4, 5] && length(winners) == 2 &&
               [r.driverid for r in by_driver] == [6, 5, 4, 3, 2, 1]
    catch e
        failed("rows", e); return false
    end
end

# 2. A `NamedTuple` read (exit code 71): the same query as `Vector{ResultNT}`, a Tables.jl row table as it is, equal row by
# row to the struct read.
function namedtuple_step()::Bool
    try
        nts = M.Result.objects.filter("raceid__year" => 2008).order_by("resultid").list(ResultNT)
        rows = results_2008()
        same = length(nts) == length(rows) &&
               all(nt.resultid == r.resultid && nt.raceid == r.raceid && nt.driverid == r.driverid &&
                   nt.position == r.position for (nt, r) in zip(nts, rows))
        istable = Tables.istable(nts) && Tables.rowaccess(nts)
        say("namedtuple", string("list(NamedTuple) ", length(nts), " rows; a Tables.jl table ", istable, "; equal to the struct read ", same))
        return same && istable
    catch e
        failed("namedtuple", e); return false
    end
end

# 3. A column table (exit code 72): `Tables.columntable` of the `NamedTuple` read, one typed `Vector` per column; the best
# position and the number of distinct drivers, read off the columns.
#
# `Tables.columntable` of the struct rows (`Vector{ResultRow}`) does not run trimmed: Tables.jl builds those columns
# through its generic row path (`_buildcolumns` over a `RefValue{Any}`), which a trimmed image has no code for, while a
# `Vector` of `NamedTuple`s has its own typed path. The wall is Tables.jl's, reproduced without PormG (#1971). The
# struct attempt prints its own line, `columntable_struct`, which the workflow checks, so the day Tables.jl's path trims
# the line changes; a `StructArray` gives the struct rows' columns today (step 4).
function columntable_step()::Bool
    ok = try
        nts = M.Result.objects.filter("raceid__year" => 2008).order_by("resultid").list(ResultNT)
        cols = Tables.columntable(nts)
        best = minimum(cols.position)
        last_place = maximum(cols.position)
        drivers = length(unique(cols.driverid))
        say("columntable", string("columns ", join(string.(Tables.columnnames(cols)), ", "), "; positions ", best, "-",
                                  last_place, "; ", drivers, " drivers; position column a Vector{Int64} ",
                                  cols.position isa Vector{Int64}))
        best == 1 && last_place == 5 && drivers == 6 && cols.position isa Vector{Int64}
    catch e
        failed("columntable", e); false
    end
    try
        struct_cols = Tables.columntable(results_2008())
        say("columntable_struct", string("columntable of list(ResultRow): ", length(struct_cols.position), " rows"))
    catch e
        # Any other failure is reported as itself (and fails the step), so every later step still runs.
        e isa MethodError || (failed("columntable_struct", e); return false)
        say("columntable_struct", "MethodError: Tables.jl's row-to-column builder for a Vector of a struct (#1971)")
    end
    return ok
end

# 4. A `StructArray` (exit code 73): rows and columns together. `filter` keeps the winners, `sort` orders by driver, and a
# column of the result is a typed `Vector`.
function structarray_step()::Bool
    try
        sa = StructArray(results_2008())
        winners = filter(r -> r.position == 1, sa)
        # From the last driver to the first: the read is in driver order, so a sort that kept its input would not pass.
        by_driver = sort(sa; by = r -> r.driverid, rev = true)
        ids = by_driver.driverid
        # The struct rows' column table: a `NamedTuple` of typed `Vector`s, what `Tables.columntable` gives a row table.
        cols = StructArrays.components(sa)
        say("structarray", string("StructArray ", length(sa), " rows; ", length(winners), " winners; driver ids ",
                                  join(string.(ids), ", "), "; components ", join(string.(keys(cols)), ", ")))
        return length(sa) == 6 && length(winners) == 2 && ids == [6, 5, 4, 3, 2, 1] &&
               winners[1] isa ResultRow && ids isa Vector{Int64} && cols.position isa Vector{Int64}
    catch e
        failed("structarray", e); return false
    end
end

# One bulk write into the empty `ResultCopy`, read back typed, compared with what was sent, and the table emptied again.
# Each container is tried on its own, so a failure names its container and the others still run.
function copy_roundtrip(label::String, make_table::F, sent::Vector{CopyNT})::Bool where {F<:Function}
    stage = "table"
    try
        table = make_table()
        stage = "handle"
        handle = M.ResultCopy.objects
        stage = "bulk_insert"
        r = PormG.bulk_insert(handle, table)::NamedTuple{(:count, :rows), Tuple{Int, Nothing}}
        stage = "read back"
        back = M.ResultCopy.objects.order_by("resultid").list(ResultCopyRow)
        stage = "delete"
        same = length(back) == length(sent) &&
               all(b.raceid == s.raceid && b.driverid == s.driverid && b.position == s.position for (b, s) in zip(back, sent))
        # Unfiltered, so every row: `_collector_predicate`'s empty arm, the wall #1971 fixed (`_entry_unfiltered`).
        removed = first(M.ResultCopy.objects.delete(allow_delete_all = true)::Tuple{Int, Dict{String, Integer}})
        say("bulk_from", string(label, ": ", r.count, " rows; ", length(back), " read back; equal ", same, "; removed ", removed))
        return r.count == length(sent) && same && removed == length(sent)
    catch e
        failed(string("bulk_from ", label, " at ", stage), e)
        # Leave the table empty for the next container, whatever was written.
        try
            M.ResultCopy.objects.delete(allow_delete_all = true)
        catch e2
            failed("bulk_from cleanup", e2)
        end
        return false
    end
end

# 5. Bulk writes from each container (exit code 74): the 2008 results, without their keys, written into `ResultCopy` from
# a `Vector` of `NamedTuple`s, from its `Tables.columntable`, from its `StructArray`, and from a `StructArray` of a struct,
# each read back and compared.
function bulk_containers_step()::Bool
    try
        sent = CopyNT[(raceid = r.raceid, driverid = r.driverid, position = r.position) for r in results_2008()]
        ok_rows = copy_roundtrip("Vector{NamedTuple}", () -> sent, sent)
        ok_cols = copy_roundtrip("columntable", () -> Tables.columntable(sent), sent)
        ok_sa = copy_roundtrip("StructArray", () -> StructArray(sent), sent)
        ok_sa_struct = copy_roundtrip("StructArray of a struct",
                                      () -> StructArray(CopyIn[CopyIn(r.raceid, r.driverid, r.position) for r in sent]), sent)
        return ok_rows & ok_cols & ok_sa & ok_sa_struct
    catch e
        failed("bulk_from", e); return false
    end
end

# What the keyless table holds: a race and a position, and no key of its own.
const TallyNT = @NamedTuple{raceid::Int64, position::Int64}

# 6. The keyless delete (exit code 75, #1971 review): the 2008 results' race and position written into `ResultTally`,
# which has no primary key, read back, then removed with an unfiltered delete. A keyless root takes `delete_objects`'
# direct arm (`DIRECT_DELETE_KEY_SENTINEL`, a bare `DELETE FROM`), which reads the collected entry through
# `_entry_unfiltered`, the accessor #1971's wall fix introduced; `ResultCopy`, keyed, never reaches that arm.
function keyless_delete_step()::Bool
    try
        sent = TallyNT[(raceid = r.raceid, position = r.position) for r in results_2008()]
        r = PormG.bulk_insert(M.ResultTally.objects, sent)::NamedTuple{(:count, :rows), Tuple{Int, Nothing}}
        back = M.ResultTally.objects.order_by("position").list(TallyNT)
        removed = first(M.ResultTally.objects.delete(allow_delete_all = true)::Tuple{Int, Dict{String, Integer}})
        left = M.ResultTally.objects.list(TallyNT)
        equal = sort(back) == sort(sent)   # the rows themselves, not only their count
        say("keyless_delete", string(r.count, " rows written; ", length(back), " read back; equal ", equal, "; removed ",
                                     removed, "; ", length(left), " left"))
        return r.count == length(sent) && equal && removed == length(sent) && isempty(left)
    catch e
        failed("keyless_delete", e)
        return false
    end
end
