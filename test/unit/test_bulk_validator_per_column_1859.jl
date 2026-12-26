# ==============================================================================
# Bulk-write validation decides each column's value check once (#1859)
#
# `_validate_field_value` chose which validator a value needs by asking up to a dozen field-kind predicates
# (`getproperty(f_meta, :type) in (…)` string compares on a field held as the `AnyField` union) on every cell. The
# answer depends on the column, not the row, so a 1,000-row bulk write asked it 1,000 times per column, and one of the
# predicates allocated each time (`_is_decimal_like_field`, measured with Profile.Allocs on a Postgres.jl bulk_insert).
# Now the decision is a typed `_ValueCheck`, made once per column by `bulk_insert`, `bulk_update` and `bulk_copy` (and
# once per value by a single-row write, as before), in the order the predicate chain had.
#
# The refusals do not change: the bulk refusal tests (test_bulk_write_cell_errors.jl, test_bulk_copy_cell_errors.jl,
# test_bulk_insert_trim_1694.jl, test_bulk_update_matrix_1841.jl) are the check on messages and locations. This file
# checks the decision itself, against the chain it replaces, for every field struct.
#
# Run: julia --project=test/integration test/unit/test_bulk_validator_per_column_1859.jl
# ==============================================================================

using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const _BV_QB = PormG.QueryBuilder
const _BV_M = PormG.Models

# The chain `_validate_field_value` ran before #1859, verbatim in its order: the oracle the decision must equal. The last arm
# is newer: the two positive integer fields had no check of their own until their range got one.
function _bv_old_chain(f)
  QB = _BV_QB
  QB._is_integer_field(f) && return :integer
  QB._is_decimal_field(f) && return :decimal
  QB._is_float_field(f) && return :float
  QB._is_date_field(f) && return :date
  QB._is_time_field(f) && return :time
  QB._is_duration_field(f) && return :duration
  QB._is_datetime_field(f) && return :datetime
  QB._is_decimal_like_field(f) && return :decimal_like
  QB._is_uuid_field(f) && return :uuid
  QB._is_boolean_field(f) && return :boolean
  QB._is_json_field(f) && return :json
  QB._is_network_field(f) && return :network
  QB._is_binary_field(f) && return :binary
  QB._is_array_field(f) && return :array
  return :none
end
const _BV_NAMES = Dict(_BV_QB._VC_NONE => :none, _BV_QB._VC_INTEGER => :integer, _BV_QB._VC_DECIMAL => :decimal,
  _BV_QB._VC_FLOAT => :float, _BV_QB._VC_DATE => :date, _BV_QB._VC_TIME => :time, _BV_QB._VC_DURATION => :duration,
  _BV_QB._VC_DATETIME => :datetime, _BV_QB._VC_DECIMAL_LIKE => :decimal_like, _BV_QB._VC_UUID => :uuid,
  _BV_QB._VC_BOOLEAN => :boolean, _BV_QB._VC_JSON => :json, _BV_QB._VC_NETWORK => :network,
  _BV_QB._VC_BINARY => :binary, _BV_QB._VC_ARRAY => :array)

@testset "Bulk-write validation decides each column's value check once (#1859)" begin

  # What: `_value_check` for one instance of every field struct `AnyField` names (and the field types an
  #   `ArrayField` takes as its base).
  # Expected: exactly the arm the old predicate chain chose — every integer field → integer, `DecimalField` →
  #   decimal, `FloatField` → float, `CharField`/`TextField`/… → none, `BinaryField` → binary, `ArrayField` → array, …
  # Why: the decision replaced the chain per cell; a field that took another arm would be validated differently.
  @testset "the decision is the chain's, for every field struct" begin
    M = _BV_M
    target = M.Model("bvtarget", bvtargetid = M.IDField())
    fields = Any[
      M.IDField(), M.IntegerField(), M.BigIntegerField(), M.PositiveIntegerField(),
      M.PositiveSmallIntegerField(), M.FloatField(), M.DecimalField(max_digits = 8, decimal_places = 2),
      M.CharField(max_length = 10), M.TextField(), M.EmailField(), M.URLField(), M.SlugField(), M.PasswordField(),
      M.DateField(), M.TimeField(), M.DateTimeField(), M.DurationField(), M.UUIDField(), M.BooleanField(),
      M.JSONField(), M.GenericIPAddressField(), M.CIDRField(), M.BinaryField(), M.ImageField(), M.FileField(),
      M.SearchVectorField(null = true), M.ArrayField(M.IntegerField()), M.ArrayField(M.CharField(max_length = 3)),
      M.ForeignKey(target, pk_field = "bvtargetid"), M.OneToOneField(target, pk_field = "bvtargetid"),
      M.ManyToManyField(target, related_name = "bvs"),
    ]
    seen = Set{Symbol}()
    for f in fields
      want = _bv_old_chain(f)
      got = _BV_NAMES[_BV_QB._value_check(f)]
      push!(seen, got)
      @test (nameof(typeof(f)), got) == (nameof(typeof(f)), want)
    end
    # The chain above asks the predicate `_value_check` asks, so the positive fields' arm is stated here.
    @test _BV_QB._value_check(M.PositiveIntegerField()) === _BV_QB._value_check(M.PositiveSmallIntegerField()) === _BV_QB._VC_INTEGER
    # Every arm the chain has is reached by some field above, except `decimal_like` (a FloatField is `float` first).
    @test setdiff(Set(values(_BV_NAMES)), seen) == Set([:decimal_like])
  end

  # What: `bulk_insert` and `bulk_update` (rendered, `show_query = :dict`, on mock SQLite) over columns of four
  #   different checks — integer, text, decimal, duration — with one bad cell in a column that is not the first.
  # Expected: the refusal names that row and that field with that column's reason, verbatim what main gives: "Error in
  #   bulk_insert, row 2 for model bvmix, field `ms`: max_digits - decimal_places is 3, …", `code`'s max_length, `lap`'s
  #   duration format, `grid`'s number; never another column's check (each column's decision is `checks[j]` beside
  #   `metas[j]`).
  # Why: the decision is made per column and indexed per cell; a misaligned index would validate a cell with its
  #   neighbour's check.
  @testset "each column's cells are checked with that column's decision" begin
    M = _BV_M
    struct Bv1859MockSl <: PormG.PormGSQLite end
    PormG.backend_sqlite_version(::Bv1859MockSl) = 3045000
    PormG.config["bv1859"] = PormG.Configuration.Settings(connections = Bv1859MockSl(), change_data = true)
    m = M.Model("bvmix", id = M.IDField(), grid = M.IntegerField(), code = M.CharField(max_length = 3, null = true),
                ms = M.DecimalField(max_digits = 5, decimal_places = 2, null = true), lap = M.DurationField(null = true))
    m.connect_key = "bv1859"
    good = (grid = 1, code = "HAM", ms = 12.5, lap = "00:01:20")
    refusal(f) = try
      f(); nothing
    catch e
      e isa PormG.InvalidValueError || rethrow()
      replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "")
    end
    ins(bad) = () -> _BV_QB.bulk_insert(m.objects, [good, merge(good, bad), good]; show_query = :dict)
    upd(bad) = () -> _BV_QB.bulk_update(m.objects, [merge((id = 1,), good), merge((id = 2,), good, bad)];
                                        columns = ["grid", "code", "ms", "lap"], match_on = "id", show_query = :dict)
    @test refusal(ins((;))) === nothing
    # The reasons `create` gives for these cells, with the source column where the formatter refuses the cell too.
    for (bad, field, reason) in (
        ((ms = 1234.5,), "ms", "max_digits - decimal_places is 3, so at most 3 digits fit before the decimal point, " *
                               "but the normalized numeric value uses 4"),
        ((code = "VERS",), "code", "max_length is 3, but the provided value has length 4"),
        ((lap = "bad",), "lap", "The duration is invalid. Accepted formats: HH:MM:SS(.sss), M:SS(.sss), or SS(.sss) (from column lap)."),
        ((grid = "x",), "grid", "expected Int64 or an integer string, got String (from column grid)."))
      for (writer, f) in (("bulk_insert", ins(bad)), ("bulk_update", upd(bad)))
        msg = refusal(f)
        @test (writer, field, msg !== nothing && occursin("Error in $writer, row 2 for model bvmix, field `$field`: ", msg)) ==
              (writer, field, true)
        @test (writer, field, msg !== nothing && occursin(reason, msg)) == (writer, field, true)
      end
    end
  end

  # What: a bulk refusal on each kind of column, through `bulk_insert`'s cell check with the column's decision.
  # Expected: the same outcome as the direct single-row check (`_validate_field_value`, which decides per value): the
  #   same error type and text, or the same return.
  # Why: the decision is handed down from the column; the answer for a cell must not depend on who decided it.
  @testset "a cell checked with its column's decision answers as the per-value check does" begin
    M = _BV_M
    m = M.Model("bvres", resultid = M.IDField(), grid = M.IntegerField(), points = M.FloatField(null = true),
                ms = M.DecimalField(max_digits = 5, decimal_places = 2, null = true),
                code = M.CharField(max_length = 3, null = true), lap = M.DurationField(null = true))
    outcome(f) = try
      (:ok, f())
    catch e
      e isa PormGError || rethrow()
      (:err, typeof(e), sprint(showerror, e))
    end
    for (field, vs) in (("grid", Any[5, "7", 2.5, "x", nothing]), ("points", Any[2.5, "1e3", "abc"]),
                        ("ms", Any[12.5, 1234.5, "1.234"]), ("code", Any["HAM", "VERS", 44]),
                        ("lap", Any["00:01:20", "bad", 3]))
      meta = m.fields[field]
      check = _BV_QB._value_check(meta)
      for v in vs
        direct = outcome(() -> _BV_QB._validate_field_value(m, field, meta, v, "bulk_insert"))
        cell = outcome(() -> _BV_QB._validate_field_value_at(m, field, meta, check, v, "bulk_insert"))
        @test (field, repr(v), cell) == (field, repr(v), direct)
      end
    end
  end
end
