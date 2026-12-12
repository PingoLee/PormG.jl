if !isdefined(Main, :PormG)
    include("common_setup.jl")
end

# A PostgreSQL TIMESTAMPTZ comes back as a ZonedDateTime; common_setup.jl does not load TimeZones.
using TimeZones

# ─────────────────────────────────────────────────────────────────────────────
# bulk_insert(…; returning=) against a real database, both engines (#671)
#
# The unit file proves the matching logic against a temp SQLite database and a mock PostgreSQL
# pool. What only a real database can show: that PostgreSQL's `RETURNING` and SQLite's read-back
# hand back the values the table actually holds — driver types included (a TIMESTAMPTZ, a
# DECIMAL) — and that the ids a real sequence pre-allocates are the ids the rows are stored under.
#
# The oracle is always an independent read of the table through the ORM, keyed by a unique label:
# `rows[i, :]` must equal what the database holds for input row i's label.
#
# Every row this file writes carries a `br671-` label and is removed in `finally`. Pre-allocation
# draws the sequence exactly as the same inserts without `returning=` would.
# ─────────────────────────────────────────────────────────────────────────────

# The table's own view of the rows, keyed by label: `label => (id, cols...)` as a NamedTuple row.
_br671_by_label(q, labels, cols) = begin
    q.filter("label__@in" => labels)
    q.values("label", cols...)
    Dict(row.label => row for row in eachrow(DataFrames.DataFrame(q)))
end

# ─────────────────────────────────────────────────────────────────────────────
# Auto pk across chunks, with a timestamp and a decimal returned.
# Five rows at chunk_size = 2 are three statements, and the `id` column is absent from the frame, so
# the ids are pre-allocated. `created_at` is filled by PormG (`auto_now_add`) and `price` is a
# DECIMAL — both are driver round-trips, which is what this layer is for.
# ─────────────────────────────────────────────────────────────────────────────
# `returning=` with the pk absent from the frame draws the ids before the INSERT. A backend that cannot
# refuses it, naming the feature, and writes nothing (#1266); the frames below that carry their pk, or
# conflict on a target, still run there.
const BR_PREALLOCATES = requires(:preallocated_keys)
if !BR_PREALLOCATES
    @testset "returning=: an auto pk is refused where keys cannot be drawn ahead (#1266)" begin
        labels = ["br671-refused-$(i)" for i in 1:2]
        df = DataFrames.DataFrame(label = labels, price = [1.5, 2.5])
        err = try
            bulk_insert(M.Django_contract_scratch.objects, df; returning = ["id", "price"])
            nothing
        catch e
            e
        end
        @test err isa PormG.BackendCapabilityError && occursin("drawing auto-increment keys", err.msg)
        q = M.Django_contract_scratch.objects
        q.filter("label__@in" => labels)
        @test !q.exists()
    end
end
BR_PREALLOCATES && @testset "returning=: auto pk, timestamp and decimal, correlated to the input (#671)" begin
    labels = ["br671-auto-$(i)" for i in 1:5]
    purge() = (q = M.Django_contract_scratch.objects; q.filter("label__@in" => labels); q.exists() && q.delete())
    purge()
    try
        # Deliberately NOT in label order, so input order and any natural table order disagree.
        order = [3, 1, 5, 2, 4]
        df = DataFrames.DataFrame(label = labels[order], price = [10.5, 20.25, 30.0, 40.75, 50.5][order])
        r = bulk_insert(M.Django_contract_scratch.objects, df;
            returning = ["id", "created_at", "price"], chunk_size = 2)
        @test r.count == 5
        @test DataFrames.nrow(r.rows) == 5

        stored = _br671_by_label(M.Django_contract_scratch.objects, labels, ["id", "created_at", "price"])
        @test r.rows.id == [stored[l].id for l in df.label]
        @test r.rows.created_at == [stored[l].created_at for l in df.label]
        @test Float64.(r.rows.price) == Float64.([stored[l].price for l in df.label])
        @test r.rows.created_at[1] isa ZonedDateTime
        # The caller's frame gained no id column.
        @test names(df) == ["label", "price"]
    finally
        purge()
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# ON CONFLICT by target: DO NOTHING leaves skipped rows missing; DO UPDATE returns the existing id.
# `label` is UNIQUE. One label exists before the call, and one is repeated inside the frame, so the
# DO NOTHING call writes two of four rows. The DO UPDATE call then rewrites a price and must hand
# back the id the row already had — which the pk could never have matched.
# ─────────────────────────────────────────────────────────────────────────────
@testset "returning=: on_conflict by target (#671)" begin
    labels = ["br671-oc-a", "br671-oc-b", "br671-oc-c"]
    purge() = (q = M.Django_contract_scratch.objects; q.filter("label__@in" => labels); q.exists() && q.delete())
    purge()
    try
        existing_id = M.Django_contract_scratch.objects.create("label" => "br671-oc-a", "price" => 1.0).id

        df = DataFrames.DataFrame(label = ["br671-oc-a", "br671-oc-b", "br671-oc-c", "br671-oc-b"],
                                  price = [2.0, 3.0, 4.0, 5.0])
        r = bulk_insert(M.Django_contract_scratch.objects, df; returning = ["id", "price"], chunk_size = 2,
            on_conflict = (action = :nothing, target = ["label"]))
        stored = _br671_by_label(M.Django_contract_scratch.objects, labels, ["id", "price"])
        @test r.count == 2
        @test isequal(r.rows.id, [missing, stored["br671-oc-b"].id, stored["br671-oc-c"].id, missing])
        # The written b is the first occurrence (3.0), and a keeps the price it had (1.0).
        @test Float64(stored["br671-oc-b"].price) == 3.0
        @test Float64(stored["br671-oc-a"].price) == 1.0

        up = DataFrames.DataFrame(label = ["br671-oc-a"], price = [9.5])
        r = bulk_insert(M.Django_contract_scratch.objects, up; returning = ["id", "price"],
            on_conflict = (action = :update, target = ["label"], set = ["price"]))
        @test r.rows.id == [existing_id]
        @test Float64.(r.rows.price) == [9.5]
    finally
        purge()
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1344 phase 4: `rows` is a table of the kind the caller passed. The same DO NOTHING call as above,
# from a `Vector` of `NamedTuple`s and from a `NamedTuple` of vectors, on every engine (keyed by the
# UNIQUE `label`, so MySQL needs no pre-allocation). Expected: a `Vector` of `NamedTuple`s and a
# `NamedTuple` of vectors back, each row holding what the table stores for its input row, a skipped
# row `missing`. Why it matters: each engine's own RETURNING or read-back result now reaches PormG's
# code without a DataFrame in between.
# ─────────────────────────────────────────────────────────────────────────────
@testset "returning=: rows come back as the caller's kind of table (#1344)" begin
    labels = ["br671-kind-a", "br671-kind-b", "br671-kind-c"]
    purge() = (q = M.Django_contract_scratch.objects; q.filter("label__@in" => labels); q.exists() && q.delete())
    purge()
    try
        existing_id = M.Django_contract_scratch.objects.create("label" => "br671-kind-a", "price" => 1.0).id
        rows = [(label = "br671-kind-a", price = 2.0), (label = "br671-kind-b", price = 3.0)]
        r = bulk_insert(M.Django_contract_scratch.objects, rows; returning = ["id", "price"],
            on_conflict = (action = :nothing, target = ["label"]))
        stored = _br671_by_label(M.Django_contract_scratch.objects, labels, ["id", "price"])
        @test r.count == 1
        @test r.rows isa Vector{<:NamedTuple} && length(r.rows) == 2
        @test isequal(getproperty.(r.rows, :id), [missing, stored["br671-kind-b"].id])
        @test Float64(r.rows[2].price) == 3.0

        cols = (label = ["br671-kind-c", "br671-kind-a"], price = [4.0, 9.5])
        r = bulk_insert(M.Django_contract_scratch.objects, cols; returning = ["id", "price"],
            on_conflict = (action = :update, target = ["label"], set = ["price"]))
        stored = _br671_by_label(M.Django_contract_scratch.objects, labels, ["id", "price"])
        @test r.rows isa NamedTuple && keys(r.rows) == (:id, :price)
        @test r.rows.id == [stored["br671-kind-c"].id, existing_id]
        @test Float64.(r.rows.price) == [4.0, 9.5]
    finally
        purge()
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Foreign-key wiring from returned ids: the use case `allocate_primary_keys` used to be the only
# answer to. Parents are inserted with `returning = ["id"]`, and children are built from those ids;
# every child must then point at the parent carrying its intended label.
# ─────────────────────────────────────────────────────────────────────────────
BR_PREALLOCATES && @testset "returning=: wire child rows from returned parent ids (#671)" begin
    parent_labels = ["br671-fk-$(i)" for i in 1:3]
    parents = () -> (q = M.Bulk_update_required_parent_scratch.objects; q.filter("label__@in" => parent_labels); q)
    children = () -> (q = M.Bulk_update_payload_scratch.objects; q.filter("label__@in" => parent_labels); q)
    purge() = (children().exists() && children().delete(); parents().exists() && parents().delete())
    purge()
    try
        pdf = DataFrames.DataFrame(label = parent_labels)
        r = bulk_insert(M.Bulk_update_required_parent_scratch.objects, pdf; returning = ["id"])
        # Each child carries its parent's label, so the join below can check the wiring.
        cdf = DataFrames.DataFrame(label = parent_labels, required_parent_id = r.rows.id)
        @test bulk_insert(M.Bulk_update_payload_scratch.objects, cdf).count == 3

        q = children()
        q.values("label", "required_parent_id__label")
        wired = DataFrames.DataFrame(q)
        @test sort(collect(zip(wired.label, wired.required_parent_id__label))) ==
              [(l, l) for l in parent_labels]
    finally
        purge()
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# A PormG-minted UUID pk (PostgreSQL only: db_sl/models.jl deliberately declares no
# `Bulk_uuid_pk_scratch`, and its comment says why). Recorded as a skip elsewhere (#1179).
# The pk is filled before the INSERT, so it is the key as it stands; nothing is allocated.
# ─────────────────────────────────────────────────────────────────────────────
if only_on(:postgres, "db_sl/models.jl declares no UUID-pk scratch table (see its comment)")
    @testset "returning=: UUID auto_add pk (#671)" begin
        labels = ["br671-uuid-$(i)" for i in 1:3]
        purge() = (q = M.Bulk_uuid_pk_scratch.objects; q.filter("label__@in" => labels); q.exists() && q.delete())
        purge()
        try
            r = bulk_insert(M.Bulk_uuid_pk_scratch.objects, DataFrames.DataFrame(label = labels);
                returning = ["token", "label"])
            @test r.rows.label == labels
            stored = _br671_by_label(M.Bulk_uuid_pk_scratch.objects, labels, ["token"])
            @test string.(r.rows.token) == [string(stored[l].token) for l in labels]
            @test length(unique(r.rows.token)) == 3
        finally
            purge()
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# The typed `returning = T` (#1836) against each engine: PostgreSQL's RETURNING (LibPQ and Postgres.jl decode it
# differently), SQLite's and MySQL's read-back. The oracle is the same independent read of the table by label.
# ─────────────────────────────────────────────────────────────────────────────
struct BR1836Scratch
    id::Int64
    label::String
    event_date::Union{Nothing, Date}
end
const BR1836Narrow = NamedTuple{(:id, :label), Tuple{Int32, String}}

# Allocated pk, three chunks, a nullable date with NULLs. Expected: `Vector{BR1836Scratch}` in input order, each id
# the one the table stores for its label, NULL dates read as `nothing`; a `NamedTuple` whose `id::Int32` takes the
# engine's integer by the width rule. Why: the allocated-key path, a nullable column and a width conversion are the
# typed form's three per-engine rules, and only a real driver delivers each engine's own cell types.
BR_PREALLOCATES && @testset "returning = T: allocated pk, a nullable date, an integer width (#1836)" begin
    labels = ["br1836-auto-$(i)" for i in 1:5]
    purge() = (q = M.Django_contract_scratch.objects; q.filter("label__@in" => labels); q.exists() && q.delete())
    purge()
    try
        order = [3, 1, 5, 2, 4]
        dates = Union{Missing, Date}[Date(1988, 5, 15), missing, Date(1988, 7, 10), missing, Date(1988, 9, 11)]
        df = DataFrames.DataFrame(label = labels[order], event_date = dates[order])
        r = bulk_insert(M.Django_contract_scratch.objects, df; returning = BR1836Scratch, chunk_size = 2)
        @test r isa NamedTuple{(:count, :rows), Tuple{Int, Vector{BR1836Scratch}}}
        @test r.count == 5
        stored = _br671_by_label(M.Django_contract_scratch.objects, labels, ["id", "event_date"])
        @test [row.id for row in r.rows] == [stored[l].id for l in df.label]
        @test [row.label for row in r.rows] == df.label
        @test isequal([row.event_date for row in r.rows], [ismissing(d) ? nothing : d for d in df.event_date])

        purge()
        n = bulk_insert(M.Django_contract_scratch.objects, df[1:2, :]; returning = BR1836Narrow)
        stored = _br671_by_label(M.Django_contract_scratch.objects, labels, ["id"])
        @test n.rows isa Vector{BR1836Narrow}
        @test [row.id for row in n.rows] == Int32[stored[l].id for l in df.label[1:2]]
    finally
        purge()
    end
end

# On every engine, keyed by the UNIQUE `label` (so MySQL needs no pre-allocation): DO UPDATE with T returns the row's
# existing id and the new label row; DO NOTHING with `Union{Missing, T}` returns `missing` for the skipped row; T with
# DO NOTHING is refused before any write; and the typed call infers. Why: the maintainer's decision on #1836 — the
# declared type decides whether a skipped row is allowed — checked where the database really skips the row.
@testset "returning = T: on_conflict by target, the type decides a skipped row (#1836)" begin
    labels = ["br1836-oc-a", "br1836-oc-b", "br1836-oc-c", "br1836-oc-x"]
    purge() = (q = M.Django_contract_scratch.objects; q.filter("label__@in" => labels); q.exists() && q.delete())
    purge()
    try
        existing_id = M.Django_contract_scratch.objects.create("label" => "br1836-oc-a", "price" => 1.0).id
        up = [(label = "br1836-oc-a", event_date = Date(1991, 3, 10)), (label = "br1836-oc-b", event_date = Date(1991, 3, 24))]
        r = bulk_insert(M.Django_contract_scratch.objects, up; returning = BR1836Scratch,
            on_conflict = (action = :update, target = ["label"], set = ["event_date"]))
        stored = _br671_by_label(M.Django_contract_scratch.objects, labels, ["id"])
        @test r.rows isa Vector{BR1836Scratch}
        @test [row.id for row in r.rows] == [existing_id, stored["br1836-oc-b"].id]
        @test [row.event_date for row in r.rows] == [Date(1991, 3, 10), Date(1991, 3, 24)]

        skip = [(label = "br1836-oc-b", event_date = Date(1991, 4, 28)), (label = "br1836-oc-c", event_date = Date(1991, 5, 12))]
        q = M.Django_contract_scratch.objects
        conflict = (action = :nothing, target = ["label"])
        s = @inferred (() -> bulk_insert(q, skip; returning = Union{Missing, BR1836Scratch}, on_conflict = conflict))()
        stored = _br671_by_label(M.Django_contract_scratch.objects, labels, ["id"])
        @test s.count == 1
        @test ismissing(s.rows[1])
        @test s.rows[2].id == stored["br1836-oc-c"].id && s.rows[2].event_date == Date(1991, 5, 12)

        err = try
            bulk_insert(M.Django_contract_scratch.objects, [(label = "br1836-oc-x", event_date = Date(1991, 6, 2))];
                        returning = BR1836Scratch, on_conflict = conflict)
            nothing
        catch e
            e
        end
        @test err isa PormG.QueryBuildError && occursin("Union{Missing, $(BR1836Scratch)}", err.msg)
        q2 = M.Django_contract_scratch.objects
        q2.filter("label" => "br1836-oc-x")
        @test !q2.exists()
    finally
        purge()
    end
end

# A `db_column` field under `returning` (#1836): `sku` is stored as `product_sku`, so PostgreSQL's RETURNING names the
# physical column and the row must come back keyed by the field (on Postgres.jl the typed form decodes RETURNING as it is
# read). Explicit ids far above any id a sequence gives (so MySQL needs no pre-allocation), then an allocated pk where the
# engine can draw one. Expected: the names and `T` return the same values, each the table's own for its row, and `name`
# NULL reads as `nothing` for `T`. Why: a wrong rename or field list on a real pool would otherwise pass every mock.
@testset "returning: a db_column field, by name and typed (#1836)" begin
    skus = ["br1836-dbc-$(i)" for i in 1:4]
    purge() = (q = M.Db_column_scratch.objects; q.filter("sku__@in" => skus); q.exists() && q.delete())
    purge()
    try
        T = NamedTuple{(:id, :sku, :name), Tuple{Int64, String, Union{Nothing, String}}}
        rows = [(id = 9_100_001, sku = skus[1], name = "Lotus"), (id = 9_100_002, sku = skus[2], name = nothing)]
        typed = bulk_insert(M.Db_column_scratch.objects, rows; returning = T)
        @test typed.rows isa Vector{T}
        @test [r.sku for r in typed.rows] == skus[1:2]
        @test [r.id for r in typed.rows] == [9_100_001, 9_100_002]
        @test typed.rows[1].name == "Lotus" && typed.rows[2].name === nothing
        more = [(id = 9_100_003, sku = skus[3], name = "Brabham")]
        named = bulk_insert(M.Db_column_scratch.objects, more; returning = ["id", "sku", "name"])
        @test getproperty.(named.rows, :sku) == [skus[3]] && getproperty.(named.rows, :id) == [9_100_003]
        if BR_PREALLOCATES
            alloc = bulk_insert(M.Db_column_scratch.objects, [(sku = skus[4], name = "Tyrrell")]; returning = T)
            q = M.Db_column_scratch.objects
            q.filter("sku" => skus[4])
            q.values("id")
            @test alloc.rows[1].id == only(q.list()).id && alloc.rows[1].sku == skus[4]
        end
    finally
        purge()
    end
end
