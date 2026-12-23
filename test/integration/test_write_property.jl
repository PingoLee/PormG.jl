# ==============================================================================
# RANDOM WRITES AGAINST A PLAIN DICTIONARY — Live-Database Property Test
#
# Property: after any sequence of writes, the table holds what a `Dict` that took the same writes holds, every row and
# every column of it but the generated `id`, whichever writer was used and whatever the chunk size; and each value is
# found by a filter on itself. Each engine is checked against the dictionary, never against another engine.
# Not covered: the table is read through PormG, so a value the read repairs passes. SQLite's read rounds a decimal to the
# column's scale, which hides extra digits in the file.
#
# Why random: the other write tests check one writer with one value. A value that one writer or one engine mishandles, a
# column shifted across a chunk boundary, or a row an UPDATE should not have touched shows only when values, writers and
# rows meet. Several of the values below were once stored wrong or refused by one writer on one engine.
#
# 80 cases of 6 writes, from fixed seeds: a failure prints its seed and its writes, and the same seed replays it.
# Self-contained: one scratch table, `write_property_lap`, made here and dropped in a `finally`.
#
#   julia -t auto --project=test/integration test/integration/test_write_property.jl
#   PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_write_property.jl
#   PORMG_DB=db_my julia -t auto --project=test/integration test/integration/test_write_property.jl
# ==============================================================================

isdefined(Main, :PORMG_F1_NOT_READ) || (global PORMG_F1_NOT_READ = true)   # one scratch table, no F1 row
if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
import Decimals
using Random: Xoshiro, shuffle

const WPROP_TABLE = "write_property_lap"

# Per column: what a caller writes => what a read gives back. `missing` stands for NULL on both sides.
const WPROP_LONG = "é"^40_000   # 80000 bytes
const WPROP_VALUES = (
    notes = ["" => "", "o'Brien \"x\" \\ %_" => "o'Brien \"x\" \\ %_", "🏁 São Paulo" => "🏁 São Paulo", " a\n" => " a\n",
             "\$1 ?" => "\$1 ?", WPROP_LONG => WPROP_LONG, missing => missing],
    stops = [0 => 0, -1 => -1, typemax(Int32) => 2147483647, big(7) => 7, Int128(-7) => -7, missing => missing],
    gap = [0.1 => 0.1, -2.5 => -2.5, 1.0e-300 => 1.0e-300, 1 / 3 => 1 / 3, 7 => 7.0, missing => missing],
    cost = [0.1 => "0.1", 1.1f0 => "1.1", "12.345" => "12.345", 3 => "3", -99999.999 => "-99999.999", missing => missing],
    pitted = [true => true, false => false, missing => missing],
    at = [DateTime(1950, 5, 13, 14) => DateTime(1950, 5, 13, 14),
          DateTime(2024, 3, 2, 15, 0, 0, 7) => DateTime(2024, 3, 2, 15, 0, 0, 7),
          "2009-03-29T06:00:00-03:00" => DateTime(2009, 3, 29, 9), DateTime(9999, 12, 31, 23, 59) => DateTime(9999, 12, 31, 23, 59),
          missing => missing],
)

# One comparable form for a value read back: a decimal by its value, a timestamp by its UTC instant.
_wprop_plain(::Val{:cost}, v) = parse(Decimals.Decimal, string(v))
_wprop_plain(::Val{:at}, v) = DateTime(v, PormG.Dates.UTC)
_wprop_plain(::Val{:pitted}, v) = v::Bool   # `isequal(1, true)` holds, so an integer read back would pass
_wprop_plain(::Val, v) = v
_wprop_read(col, v) = (v === missing || v === nothing) ? missing : _wprop_plain(Val(col), v)
_wprop_want(col, v) = (v === missing || col === :at) ? v : _wprop_plain(Val(col), v)

_wprop_table(Lap) = Dict(row[:ref] => Dict(c => _wprop_read(c, row[c]) for c in keys(WPROP_VALUES))
                         for row in Lap.objects.values("ref", string.(keys(WPROP_VALUES))...).list())

_wprop_say(v) = (r = repr(v); length(r) > 80 ? "$(first(r, 40))… ($(length(r)) characters)" : r)
# What a failure message says of a table that is not the expected one.
_wprop_diff(got, want) = join(vcat(
    ["$ref: in the table: $(haskey(got, ref)), expected: $(haskey(want, ref))" for ref in symdiff(keys(got), keys(want))],
    ["$ref.$c: read $(_wprop_say(got[ref][c])), expected $(_wprop_say(want[ref][c]))" for ref in intersect(keys(got), keys(want))
     for c in keys(WPROP_VALUES) if !isequal(got[ref][c], want[ref][c])]), "\n")
# The long value by its name, so it does not hide the rest of a message.
_wprop_short(text) = replace(text, WPROP_LONG => "<WPROP_LONG>")

# One random write: the call, which returns whether the write's own result is right, its source for a failure message, and
# the dictionary after it. No `@test` in the call: one that raises is recorded and swallowed, and the log would not show it.
function _wprop_write(rng, Lap, want)
    cols = shuffle(rng, collect(keys(WPROP_VALUES)))[1:rand(rng, 1:4)]
    pick() = Dict(c => rand(rng, WPROP_VALUES[c]) for c in cols)
    # One pair type, so a call is not compiled again for each mix of value types.
    pairs(v) = Pair{String,Any}[string(c) => first(v[c]) for c in cols]
    stored(v) = Dict(c => _wprop_want(c, last(v[c])) for c in cols)
    empty_row = Dict{Symbol,Any}(c => missing for c in keys(WPROP_VALUES))
    after = deepcopy(want)
    have = sort!(collect(String, keys(want)))
    top = maximum(ref -> parse(Int, chopprefix(ref, "lap")), have; init = 0)
    fresh(n) = ["lap$(top + i)" for i in 1:n]
    kind = isempty(have) ? rand(rng, (:create, :bulk_insert)) :
           rand(rng, (:create, :bulk_insert, :update, :save, :update_or_create, :bulk_update, :delete))
    if kind in (:create, :update, :save, :update_or_create, :delete)
        ref = kind === :create ? only(fresh(1)) : rand(rng, have)
        v = pick()
        after[ref] = merge(get(want, ref, empty_row), stored(v))
        call = if kind === :create
            () -> Lap.objects.create(Pair{String,Any}("ref", ref), pairs(v)...)[:ref] == ref
        elseif kind === :update
            () -> Lap.objects.filter("ref" => ref).update(pairs(v)...) == 1
        elseif kind === :save
            function ()
                row = Lap.objects.get("ref" => ref)
                foreach(p -> setproperty!(row, Symbol(first(p)), last(p)), pairs(v))
                row.save()
                return true
            end
        elseif kind === :update_or_create
            () -> last(Lap.objects.update_or_create("ref" => ref; defaults = pairs(v))) == false
        else
            delete!(after, ref)
            () -> first(Lap.objects.filter("ref" => ref).delete()) == 1
        end
        return call, "$kind $ref $(kind === :delete ? "" : pairs(v))", after
    end
    refs = kind === :bulk_insert ? fresh(rand(rng, 1:5)) : shuffle(rng, have)[1:rand(rng, 1:min(5, end))]
    vs = [pick() for _ in refs]
    for (ref, v) in zip(refs, vs)
        after[ref] = merge(get(want, ref, empty_row), stored(v))
    end
    # `identity.` narrows the column's type and converts no value, as `[…]` would (`1.1f0` beside a `Float64`).
    df = DataFrame([string(c) => identity.(Any[first(v[c]) for v in vs]) for c in cols])
    df.ref = refs
    chunk = rand(rng, (1, 2, 1000))
    call = kind === :bulk_insert ? () -> bulk_insert(Lap.objects, df; chunk_size = chunk).count == length(refs) :
           () -> bulk_update(Lap.objects, df; columns = string.(cols), match_on = ["ref"], chunk_size = chunk).count == length(refs)
    return call, "$kind chunk_size=$chunk $([ref => pairs(v) for (ref, v) in zip(refs, vs)])", after
end

@testset "random writes match a dictionary that took the same writes ($(PORMG_DB_FOLDER))" begin
    pool = PormG.config[PORMG_DB_FOLDER].connections
    Lap = Models.Model(WPROP_TABLE; id = Models.IDField(), ref = Models.CharField(max_length = 20, unique = true),
                       notes = Models.TextField(null = true), stops = Models.IntegerField(null = true),
                       gap = Models.FloatField(null = true),
                       cost = Models.DecimalField(max_digits = 8, decimal_places = 3, null = true),
                       pitted = Models.BooleanField(null = true), at = Models.DateTimeField(null = true))
    Lap.connect_key = PORMG_DB_FOLDER
    drop_scratch_tables!(pool, WPROP_TABLE)
    try
        PormG.Migrations.ensure_table!(Lap, PORMG_DB_FOLDER)

        # What: 80 seeded sequences of 6 writes. Expected: after each write the whole table equals the dictionary.
        # Why: comparing every row and column also catches a write that changed one it was not asked to.
        @testset "sequences of writes" begin
            for seed in 1:80
                rng, want, log = Xoshiro(seed), Dict{String,Dict{Symbol,Any}}(), String[]
                Lap.objects.delete(allow_delete_all = true)
                for _ in 1:6
                    call, source, want = _wprop_write(rng, Lap, want)
                    push!(log, _wprop_short(source))
                    problem = try
                        right = call()
                        got = _wprop_table(Lap)
                        !isequal(got, want) ? "the table differs:\n" * _wprop_diff(got, want) :
                        right ? "" : "the table is right, the write's own result is not"
                    catch e
                        e isa InterruptException && rethrow()
                        "the write or the read raised: " * first(sprint(showerror, e), 400)
                    end
                    ok = isempty(problem)
                    ok || @error "seed $seed, last write: $(first(_wprop_short(problem), 2000))\nwrites:\n$(join(log, "\n"))"
                    @test ok
                    ok || break
                end
            end
        end

        # What: each value written by `create`, then filtered on as it was given, and on the column's next value.
        # Expected SQL: `WHERE "ref" = ? AND "<column>" = ?`, one row, then none. Why: a filter formats its value on its
        #   own path, and a value stored right but filtered wrong finds nothing, with no error.
        @testset "a written value is found by a filter on it" begin
            Lap.objects.delete(allow_delete_all = true)
            for col in keys(WPROP_VALUES)
                values = [given for (given, _) in WPROP_VALUES[col] if given !== missing]
                for (i, given) in enumerate(values)
                    ref = "$col$i"
                    Lap.objects.create("ref" => ref, string(col) => given)
                    @test Lap.objects.filter("ref" => ref, string(col) => given).count() == 1
                    @test Lap.objects.filter("ref" => ref, string(col) => values[mod1(i + 1, end)]).count() == 0
                end
            end
        end
    finally
        drop_scratch_tables!(pool, WPROP_TABLE)
    end
end
