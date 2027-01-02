# Validating a value against its field before it is bound (#130 split this out of
# `sanitization.jl`, which keeps the identifier rule and the LIKE wildcard escape): the refusal
# builder, the field-kind predicates, numeric normalization, the `_validate_*_value` family, single
# value vs collection, and `validate_field_data` — the entry point the insert/update path calls.

function _validation_error(operation::String, model::PormGModel, field::String, message::String;
                           suggestion::Union{Nothing, String}=nothing, kind::Symbol=:other)
    # A write refusal names the operation, model and field, and why — never the value (#971): a
    # bound value can be a secret, and an app may return `e.msg` to an HTTP client. The rendering
    # lives in `InvalidValueError`'s constructor, the one place every refusal's text is assembled.
    suffix = suggestion === nothing ? "" : " Suggested fix: $suggestion"
    throw(InvalidValueError("$message$suffix", kind; op = operation, model = model.name, field = field))
end

function _type_mismatch_error(operation::String, model::PormGModel, field::String, value::Any, expected::String; suggestion::Union{Nothing, String}=nothing)
    actual_type = value === nothing ? "Nothing" : ismissing(value) ? "Missing" : string(typeof(value))
    _validation_error(operation, model, field, "expected $expected, got $actual_type"; suggestion=suggestion, kind=:type)
end

# A formatter's refusal, caught by a validator: keep its reason and kind, add the location. Any other
# error is named by its type alone — a `MethodError`'s or a `Dates` parser's own text quotes the
# value it was given.
#
# #1599 layer 7: `e` is a caught exception, untyped, so the keyword call takes it unspecialized; with
# one method, every validator's call into this is static. In a trimmed image that keyword call had no
# compiled target, so a refused value raised a `MethodError` in place of its refusal. A formatter's
# `InvalidValueError` is read at its type; any other error takes the open arm.
function _formatter_refusal(@nospecialize(e), operation::String, model::PormGModel, field::String;
                            suggestion::Union{Nothing, String}=nothing)
    (e isa InterruptException || e isa StackOverflowError) && rethrow(e)
    e isa InvalidValueError &&
        _validation_error(operation, model, field, e.reason; suggestion=suggestion, kind=e.kind)
    _formatter_refusal_other(e, operation, model, field, suggestion)
end
@noinline _formatter_refusal_other(@nospecialize(e), operation::String, model::PormGModel, field::String,
                                   suggestion::Union{Nothing, String}) =
    _validation_error(operation, model, field, "the value could not be formatted ($(typeof(e)))"; suggestion=suggestion)

# `"SMALLINT"` is `PositiveSmallIntegerField` and `"INTEGER UNSIGNED"` is `PositiveIntegerField`.
function _is_integer_field(f_meta)::Bool
    return getproperty(f_meta, :type) in ("INTEGER", "BIGINT", "SMALLINT", "INTEGER UNSIGNED")
end

# The integers a field's column holds, by the type tag the DDL is rendered from, and what to declare for a value
# outside them. SQLite's `INTEGER` holds 64 bits whatever the field, so there the declared range is the only one.
function _integer_range(f_meta)::Tuple{Int64, Int64}
    type = getproperty(f_meta, :type)
    type == "INTEGER" && return (Int64(typemin(Int32)), Int64(typemax(Int32)))
    type == "SMALLINT" && return (0, Models.POSITIVE_SMALL_INTEGER_MAX)
    type == "INTEGER UNSIGNED" && return (0, Models.POSITIVE_INTEGER_MAX)
    return (typemin(Int64), typemax(Int64))
end
function _integer_range_fix(f_meta)::String
    type = getproperty(f_meta, :type)
    type == "INTEGER" && return "declare the field as a BigIntegerField to store it"
    type == "BIGINT" && return "a column of integers holds 64 bits at most; store it in a DecimalField or a CharField"
    return "declare the field as an IntegerField or a BigIntegerField to store it"
end

function _is_decimal_field(f_meta)::Bool
    return getproperty(f_meta, :type) == "DECIMAL"
end

function _is_float_field(f_meta)::Bool
    return getproperty(f_meta, :type) in ("FLOAT", "DOUBLE PRECISION")
end

function _is_decimal_like_field(f_meta)::Bool
    return getproperty(f_meta, :type) in ("DECIMAL", "FLOAT", "DOUBLE PRECISION")
end

function _is_date_field(f_meta)::Bool
    return getproperty(f_meta, :type) == "DATE"
end

function _is_time_field(f_meta)::Bool
    return getproperty(f_meta, :type) == "TIME"
end

function _is_duration_field(f_meta)::Bool
    return getproperty(f_meta, :type) == "INTERVAL"
end

function _is_datetime_field(f_meta)::Bool
    return getproperty(f_meta, :type) in ("TIMESTAMPTZ", "TIMESTAMP")
end

function _is_uuid_field(f_meta)::Bool
    return getproperty(f_meta, :type) == "UUID"
end

function _is_boolean_field(f_meta)::Bool
    return getproperty(f_meta, :type) == "BOOLEAN"
end

function _is_json_field(f_meta)::Bool
    return getproperty(f_meta, :type) in ("JSON", "JSONB")
end

# `GenericIPAddressField` (`"INET"`) and `CIDRField` (`"CIDR"`), #28.
function _is_network_field(f_meta)::Bool
    return getproperty(f_meta, :type) in ("INET", "CIDR")
end

# Keyed on the STRUCT, not on `f_meta.type`, unlike every predicate above (#296). `ImageField` and
# `FileField` also carry `type == "BLOB"` — they are `sImageField` and store a filesystem *path* as
# text — so a `type`-based test would route their string values into the byte validator and reject
# them. `sBinaryField` is the only struct that actually holds bytes.
function _is_binary_field(f_meta)::Bool
    return f_meta isa sBinaryField
end

# `ArrayField` (#28). Keyed on the struct for the binary predicate's reason: its `type` tag,
# `"ARRAY"`, names no element type, and the base field is what every per-element check reads.
function _is_array_field(f_meta)::Bool
    return f_meta isa sArrayField
end

# #1859 — WHICH value check a column takes, decided once from its field struct. `_validate_field_value` asked the
# predicates above on every cell — up to a dozen `getproperty(f_meta, :type)` string compares, on a field held as the
# `AnyField` union, one of them allocating — though the answer depends on the column, not the row. The bulk writers
# decide it once per column, before the row loop, and hand the typed decision down; a single-row write decides it once
# per value, as it decided before. The order is the one the check chain below had, so a field takes the arm it took.
@enum _ValueCheck::UInt8 begin
  _VC_NONE
  _VC_INTEGER
  _VC_DECIMAL
  _VC_FLOAT
  _VC_DATE
  _VC_TIME
  _VC_DURATION
  _VC_DATETIME
  _VC_DECIMAL_LIKE
  _VC_UUID
  _VC_BOOLEAN
  _VC_JSON
  _VC_NETWORK
  _VC_BINARY
  _VC_ARRAY
end
function _value_check(f_meta)::_ValueCheck
  if f_meta isa Models.sRelationalColumn   # #2081: a key is checked as the field it ends in
    referenced = Models.value_field(f_meta)
    return referenced === f_meta ? _VC_INTEGER : _value_check(referenced)
  end
  _is_integer_field(f_meta) && return _VC_INTEGER
  _is_decimal_field(f_meta) && return _VC_DECIMAL
  _is_float_field(f_meta) && return _VC_FLOAT
  _is_date_field(f_meta) && return _VC_DATE
  _is_time_field(f_meta) && return _VC_TIME
  _is_duration_field(f_meta) && return _VC_DURATION
  _is_datetime_field(f_meta) && return _VC_DATETIME
  _is_decimal_like_field(f_meta) && return _VC_DECIMAL_LIKE
  _is_uuid_field(f_meta) && return _VC_UUID
  _is_boolean_field(f_meta) && return _VC_BOOLEAN
  _is_json_field(f_meta) && return _VC_JSON
  _is_network_field(f_meta) && return _VC_NETWORK
  _is_binary_field(f_meta) && return _VC_BINARY
  _is_array_field(f_meta) && return _VC_ARRAY
  return _VC_NONE
end

function _string_uses_scientific_notation(value::AbstractString)::Bool
    return occursin(r"^[+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)[eE][+-]?[0-9]+$", strip(value))
end

const _MAX_EXPANDED_EXPONENT = 10_000

function _expand_scientific_notation(value::AbstractString)::String
    # Either side of the point may be empty — `"5.e3"` and `".5e3"` are numbers `format_number_sql`
    # accepts, and `_string_uses_scientific_notation` above already matches both. Requiring a digit on
    # each side left them unexpanded, so `"5.e3"` counted as 1 whole digit and the whole-digit bound
    # let 5000 into a `DecimalField(5, 2)` (#761).
    match_result = match(r"^([+-]?)([0-9]*)(?:\.([0-9]*))?[eE]([+-]?[0-9]+)$", value)
    match_result === nothing && return value

    sign, integer_part, fractional_part, exponent_str = match_result.captures
    fractional_part = fractional_part === nothing ? "" : fractional_part
    isempty(integer_part) && isempty(fractional_part) && return value
    digits = integer_part * fractional_part
    # The exponent is caller-sized text, and expanding it literally is unbounded work. A zero mantissa
    # passes `format_number_sql` at any exponent (0.0 is finite) — `"0e9000000000000000000"` asked
    # `repeat` for 9e18 zeros, and one past Int64 raised `OverflowError` — and a zero-PADDED mantissa
    # lets a huge exponent through too, because the padding cancels it: `"0.000…0001e10004"` is 1000.
    # So zero is zero at any exponent, and what is clamped is where the point LANDS, never the
    # exponent alone (which would move the point short of the padding and miscount the value). No
    # `NUMERIC` holds more than 1000 digits (PostgreSQL's cap on a declared precision; SQLite's is 15,
    # #648), so a point that lands past the cap marks a value too wide either way, and every value
    # that could fit is expanded exactly — `_decimal_digit_counts` drops the padding as leading zeros.
    all(==('0'), digits) && return "0"
    decimal_index = length(integer_part)
    # Bound the exponent by a magnitude no input's padding reaches (an input string is far shorter
    # than 2^40), so the sum cannot overflow; an exponent past Int64 takes that bound's sign.
    parsed_exponent = tryparse(Int, exponent_str)
    exponent = parsed_exponent === nothing ?
        (startswith(exponent_str, '-') ? -(1 << 40) : 1 << 40) :
        clamp(parsed_exponent, -(1 << 40), 1 << 40)
    target_index = clamp(decimal_index + exponent, -_MAX_EXPANDED_EXPONENT, length(digits) + _MAX_EXPANDED_EXPONENT)

    if target_index <= 0
        return string(sign, "0.", repeat("0", -target_index), digits)
    elseif target_index >= length(digits)
        return string(sign, digits, repeat("0", target_index - length(digits)))
    end

    return string(sign, digits[1:target_index], ".", digits[target_index + 1:end])
end

function _trim_fixed_point(value::AbstractString)::String
    trimmed = value
    if occursin('.', trimmed)
        trimmed = replace(trimmed, r"0+$" => "")
        trimmed = replace(trimmed, r"\.$" => "")
    end
    return trimmed in ("-0", "+0", "") ? "0" : trimmed
end

function _normalized_numeric_string(value)::String
    base = if value isa AbstractString
        strip(Models.format_number_sql(value))
    elseif value isa Integer
        string(value)
    elseif value isa AbstractFloat || value isa Decimals.Decimal
        string(value)
    else
        formatted = Models.format_number_sql(value)
        formatted isa AbstractString ? strip(formatted) : string(formatted)
    end

    return _trim_fixed_point(_expand_scientific_notation(base))
end

# The digits a value occupies in a `NUMERIC(p, s)` column, split at the point (#761): `whole` is
# checked against `p - s`, `frac` against `s`, and their sum against `p`. Leading zeros of the
# integer part are not digits — PostgreSQL stores `0.55` in `NUMERIC(2, 2)` — which is the fit rule
# the SQLite read parser applies (`Dialect._parse_sqlite_decimal`) and Django's `DecimalValidator`
# checks. Counting them used to refuse `0.55` there while accepting `1.5`, which does not fit.
function _decimal_digit_counts(value)::Tuple{Int, Int}
    value_str = replace(_normalized_numeric_string(value), r"^[+-]" => "")
    point_index = findfirst(==('.'), value_str)
    int_part = point_index === nothing ? value_str : value_str[1:point_index - 1]
    frac_part = point_index === nothing ? "" : value_str[point_index + 1:end]
    return (length(lstrip(==('0'), int_part)), length(frac_part))
end

function _validate_integer_value(model::PormGModel, field::String, value::Any, operation::String)
    if value isa Bool
        _type_mismatch_error(operation, model, field, value, "Int64 or an integer string"; suggestion="pass 0 or 1 as Int64, not Bool")
    elseif value isa Integer
        return true
    elseif value isa Decimals.Decimal
        try
            Int64(value)
            return true
        catch e
            e isa InterruptException && rethrow()   # #1866: a Ctrl-C is not a fractional Decimal
            # The conversion error (InexactError: a fractional Decimal) becomes the refusal below.
            _type_mismatch_error(operation, model, field, value, "Int64, an integer-valued Decimal, or an integer string"; suggestion="round or convert the Decimal to Int64 before calling $operation")
        end
    elseif value isa AbstractString
        stripped = strip(value)
        if _string_uses_scientific_notation(stripped)
            _type_mismatch_error(operation, model, field, value, "Int64 or an integer string"; suggestion="replace scientific notation with a literal integer string like \"123\"")
        end
        # The formatter binds the TEXT, so the check is its grammar (#773): the bare parser also reads
        # `0x`/`0b`/`0o`, and even with `base = 10` it takes a space after the sign (`"+ 1"`).
        if Models.has_non_decimal_prefix(stripped)
            _type_mismatch_error(operation, model, field, value, "Int64 or an integer string"; suggestion="write the integer in base 10 — the 0x, 0b and 0o prefixes are not accepted")
        end
        if !Models.is_base10_number(stripped) || tryparse(Int64, stripped; base = 10) === nothing
            _type_mismatch_error(operation, model, field, value, "Int64 or an integer string"; suggestion="convert the value to Int64 before calling $operation")
        end
        return true
    elseif value isa AbstractFloat
        _type_mismatch_error(operation, model, field, value, "Int64 or an integer string"; suggestion="convert the value with Int64(...) before calling $operation")
    else
        _type_mismatch_error(operation, model, field, value, "Int64, an integer-valued Decimal, or an integer string")
    end
end

# An integer, as text or as a `Decimal`, that no `Int64` holds. It is an integer, so its refusal is the range's, as the
# same number given as a `BigInt` gets, and not a wrong type's.
_integer_past_int64(value)::Bool = false
function _integer_past_int64(value::Decimals.Decimal)::Bool
    q = Models._decimal_exponent(value)
    return _outside_range(value, typemin(Int64), typemax(Int64)) && (q >= 0 || iszero(rem(BigInt(value.c), BigInt(10)^(-q))))
end
function _integer_past_int64(value::AbstractString)::Bool
    text = strip(value)
    return occursin(r"^[+-]?[0-9]+$", text) && tryparse(Int64, text; base = 10) === nothing
end

# Is `value` a number outside `lo:hi`? Anything else is `false`: what is no number is another check's to refuse.
_outside_range(value, lo::Int64, hi::Int64)::Bool = false
_outside_range(value::Bool, lo::Int64, hi::Int64)::Bool = false
_outside_range(value::Integer, lo::Int64, hi::Int64)::Bool = !(lo <= value <= hi)
_outside_range(value::AbstractFloat, lo::Int64, hi::Int64)::Bool = !isnan(value) && !(lo <= value <= hi)
# Compared as whole numbers, so a fraction and a number past 64 bits get an answer, and a large exponent is never expanded.
function _outside_range(value::Decimals.Decimal, lo::Int64, hi::Int64)::Bool
    c, q = BigInt(value.c), Models._decimal_exponent(value)
    iszero(c) && return !(lo <= 0 <= hi)
    q > 19 && return true
    whole = ndigits(c) + q                      # digits before the point
    whole > 19 && return true                   # 10^19 and up: no `Int64`
    whole <= 0 && return Models._decimal_negative(value) && lo >= 0   # between -1 and 1
    n = (Models._decimal_negative(value) ? -c : c) * BigInt(10)^max(q, 0)
    scale = BigInt(10)^max(-q, 0)
    return !(lo * scale <= n <= hi * scale)
end
function _outside_range(value::AbstractString, lo::Int64, hi::Int64)::Bool
    text = strip(value)
    Models.is_base10_number(text) || return false
    n = tryparse(Int64, text; base = 10)
    n === nothing || return !(lo <= n <= hi)
    _integer_past_int64(text) && return true   # not through a float: 2^63 + 1 rounds to a bound
    x = tryparse(Float64, text)   # "1e6"
    return x !== nothing && !(lo <= x <= hi)
end

# The value fits the declared field, on every engine and before any SQL. PostgreSQL and MySQL refused it when the
# statement ran, as a `StatementError`; SQLite stored it, so a development database took what production refuses.
# Writers only: a filter compares, and a number no row can hold matches no row.
function _validate_integer_range(model::PormGModel, field::String, f_meta, value::Any, operation::String)
    lo, hi = _integer_range(f_meta)
    _outside_range(value, lo, hi) || return true
    _integer_range_error(model, field, f_meta, lo, hi, operation)
end
_integer_range_error(model::PormGModel, field::String, f_meta, lo::Int64, hi::Int64, operation::String) =
    _validation_error(operation, model, field, "the integer is out of range: this field holds $lo to $hi.";
                      suggestion = _integer_range_fix(f_meta), kind = :range)

# `get_or_create`'s lookup value, which reaches the database in a SELECT before the row's own checks run. Its range alone:
# the filter and the INSERT keep their own refusals for the rest.
@noinline function _refuse_lookup_out_of_range(model::PormGModel, field::String, @nospecialize(value))::Nothing
    f_meta = model.fields[field]
    _value_check(f_meta) === _VC_INTEGER || return nothing
    lo, hi = _integer_range(f_meta)
    _outside_range_at(value, lo, hi) && _integer_range_error(model, field, f_meta, lo, hi, "get_or_create")
    return nothing
end
# The value at its type, as `_validate_field_value_at` walks it (#1599 layer 7).
@noinline function _outside_range_at(@nospecialize(value), lo::Int64, hi::Int64)::Bool
    value isa Int64 && return _outside_range(value, lo, hi)
    value isa String && return _outside_range(value, lo, hi)
    value isa Float64 && return _outside_range(value, lo, hi)
    value isa Bool && return false
    value isa SubString{String} && return _outside_range(value, lo, hi)
    value isa Decimals.Decimal && return _outside_range(value, lo, hi)
    value isa Int32 && return _outside_range(value, lo, hi)
    value isa Union{Integer, AbstractFloat, AbstractString} && return _outside_range_other(value, lo, hi)
    return false
end
@noinline _outside_range_other(@nospecialize(value), lo::Int64, hi::Int64)::Bool = _outside_range(value, lo, hi)

function _validate_decimal_value(model::PormGModel, field::String, value::Any, operation::String)
    if value isa Bool
        _type_mismatch_error(operation, model, field, value, "a numeric value or numeric string"; suggestion="pass an Int64, Float64, Decimals.Decimal, or a literal numeric string")
    elseif value isa Integer || value isa Decimals.Decimal
        return true
    elseif value isa AbstractFloat
        isfinite(value) || _validation_error(operation, model, field, "non-finite numeric values are not allowed"; suggestion="pass a finite Float64 value")
        return true
    elseif value isa AbstractString
        try
            Models.format_number_sql(value)
            return true
        catch e
            _formatter_refusal(e, operation, model, field; suggestion="pass a literal numeric string like \"123.45\" or a Julia numeric value")
        end
    else
        _type_mismatch_error(operation, model, field, value, "a numeric value or numeric string"; suggestion="pass an Int64, Float64, Decimals.Decimal, or a literal numeric string")
    end
end

function _validate_float_value(model::PormGModel, field::String, value::Any, operation::String)
    if value isa Bool
        _type_mismatch_error(operation, model, field, value, "a finite numeric value or numeric string"; suggestion="pass an Int64, Float64, Decimals.Decimal, or a parseable numeric string")
    elseif value isa Integer || value isa Decimals.Decimal
        return true
    elseif value isa AbstractFloat
        isfinite(value) || _validation_error(operation, model, field, "non-finite numeric values are not allowed"; suggestion="pass a finite Float64 value")
        return true
    elseif value isa AbstractString
        stripped = strip(value)
        isempty(stripped) && _validation_error(operation, model, field, "the value is empty and cannot be used as a number"; suggestion="pass a parseable numeric string like \"123.45\"")
        if occursin(r"^[+-]?[0-9]+,[0-9]+$", stripped)
            _validation_error(operation, model, field, "comma decimal separators are not supported"; suggestion="use '.' as the decimal separator")
        end
        # `tryparse(Float64, …)` takes hex (`"0x10"`, `"0x1p4"`), and the formatter binds the text (#773).
        if Models.has_non_decimal_prefix(stripped)
            _type_mismatch_error(operation, model, field, value, "a finite numeric value or numeric string"; suggestion="write the number in base 10 — the 0x, 0b and 0o prefixes are not accepted")
        end
        parsed = Models.is_base10_number(stripped) ? tryparse(Float64, stripped) : nothing
        parsed === nothing && _type_mismatch_error(operation, model, field, value, "a finite numeric value or numeric string"; suggestion="pass a parseable numeric string like \"123.45\" or \"1.23e4\"")
        isfinite(parsed) || _validation_error(operation, model, field, "non-finite numeric values are not allowed"; suggestion="pass a finite Float64 value")
        return true
    else
        _type_mismatch_error(operation, model, field, value, "a finite numeric value or numeric string"; suggestion="pass an Int64, Float64, Decimals.Decimal, or a parseable numeric string")
    end
end

function _validate_date_value(model::PormGModel, field::String, value::Any, operation::String)
    if value isa Union{Date, DateTime, ZonedDateTime}
        Models._date_in_range(value) || _validation_error(operation, model, field, Models._DATE_YEAR_MESSAGE; kind = :range)   # #2035
        return true
    elseif value isa AbstractString
        try
            Models.format_date_sql(value)
            return true
        catch e
            _formatter_refusal(e, operation, model, field; suggestion="pass a Date, DateTime, ZonedDateTime, or a YYYY-MM-DD string")
        end
    else
        _type_mismatch_error(operation, model, field, value, "a Date, DateTime, ZonedDateTime, or YYYY-MM-DD string"; suggestion="normalize the value to a calendar date before calling $operation")
    end
end

# #1904: the rule is `TimeField`'s formatter's (`Models.format_time_sql`), as the date check's is
# `format_date_sql`: one definition, which every filter position reaches through the column's formatter.
function _validate_time_value(model::PormGModel, field::String, value::Any, operation::String)
    if value isa Union{Time, AbstractString}
        try
            Models.format_time_sql(value)
            return true
        catch e
            _formatter_refusal(e, operation, model, field; suggestion="pass a Time object or an HH:MM:SS string")
        end
    else
        _type_mismatch_error(operation, model, field, value, "a Time object or time string"; suggestion="use Time(...) or normalize to HH:MM:SS")
    end
end

function _validate_duration_value(model::PormGModel, field::String, value::Any, operation::String)
    try
        Models.format_duration_sql(value)
        return true
    catch e
        e isa InterruptException && rethrow()   # #1866: the other arm would make a Ctrl-C a type mismatch
        if value isa Union{Period, Dates.CompoundPeriod, AbstractString}
            _formatter_refusal(e, operation, model, field; suggestion="pass a Period, CompoundPeriod, or a duration string like \"1:27.452\"")
        else
            _type_mismatch_error(operation, model, field, value, "a Period, CompoundPeriod, or duration string"; suggestion="use Minute(1) + Second(27) + Millisecond(452) or a string like \"1:27.452\"")
        end
    end
end

function _validate_datetime_value(model::PormGModel, field::String, value::Any, operation::String)
    if value isa Union{DateTime, ZonedDateTime}
        Models._utc_in_range(value) || _validation_error(operation, model, field, Models._DATETIME_YEAR_MESSAGE; kind = :range)   # #2035
        return true
    elseif value isa AbstractString
        try
            Models.format_timezone_sql(value)
            return true
        catch e
            _formatter_refusal(e, operation, model, field; suggestion="pass a DateTime, ZonedDateTime, or a datetime string matching the configured timestamp format")
        end
    else
        _type_mismatch_error(operation, model, field, value, "a DateTime, ZonedDateTime, or timezone-aware datetime string"; suggestion="use DateTime(...) or ZonedDateTime(...)")
    end
end

function _validate_uuid_value(model::PormGModel, field::String, value::Any, operation::String)
    if value isa UUIDs.UUID
        return true
    elseif value isa AbstractString
        try
            Models.format_uuid_sql(value)
            return true
        catch e
            _formatter_refusal(e, operation, model, field; suggestion="pass a UUID or a string in the format xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx")
        end
    else
        _type_mismatch_error(operation, model, field, value, "a UUID or UUID-formatted string"; suggestion="use UUIDs.uuid4() or a string like \"550e8400-e29b-41d4-a716-446655440000\"")
    end
end

# #1290: what `format_bool_sql` takes. An integer other than 0 or 1 is left to its `:range` refusal
# (#949), which the bind step reports with the field.
function _validate_boolean_value(model::PormGModel, field::String, value::Any, operation::String)
    value isa Integer && return true
    _type_mismatch_error(operation, model, field, value, "true, false, 0 or 1"; suggestion="pass a Bool")
end

# The family check lives here rather than in the formatter: `protocol` is a slot of the field, and the
# formatter is one named function per field shape (see `Models.check_ip_protocol`). Every writer calls
# `_validate_field_value`, so every writer gets it.
function _validate_network_value(model::PormGModel, field::String, f_meta, value::Any, operation::String)
    cidr = getproperty(f_meta, :type) == "CIDR"
    example = cidr ? "\"10.0.0.0/24\"" : "\"10.0.0.1\""
    if value isa Union{AbstractString, Sockets.IPAddr}
        try
            text = Models.apply_formatter(f_meta.formatter, value)   # #1599: at the formatter's type
            hasproperty(f_meta, :protocol) && Models.check_ip_protocol(f_meta.protocol, text)
            return true
        catch e
            e isa InvalidValueError || rethrow()
            _formatter_refusal(e, operation, model, field; suggestion="pass an address string like $example or a Sockets.IPv4 / Sockets.IPv6")
        end
    else
        _type_mismatch_error(operation, model, field, value, cidr ? "a CIDR network string" : "an IP address string"; suggestion="pass a string like $example or a Sockets.IPv4 / Sockets.IPv6")
    end
end

# #28. The shape first (a one-dimensional vector, a tuple, or an array literal), then each element
# exactly as the base field validates a scalar — so `ArrayField(CharField(max_length = 3))` refuses
# `["abcd"]` with CharField's own max_length message, naming the element. A NULL element is the base
# field's `null` rule. The formatter re-checks all of this; running it here first is what puts the
# model and field in the message, as every other field's validator does.
function _validate_array_value(model::PormGModel, field::String, f_meta, value::Any, operation::String)
    value isa PormGArrayLiteral && return true
    elems = if value isa AbstractString
        try
            Models.parse_pg_array_literal(value)
        catch e
            e isa InvalidValueError || rethrow()
            _formatter_refusal(e, operation, model, field; suggestion="pass a Vector, e.g. [1, 2]")
        end
    elseif value isa Union{AbstractVector, Tuple}
        value
    else
        _type_mismatch_error(operation, model, field, value, "a Vector (an ArrayField holds a one-dimensional array)";
                             suggestion=value isa AbstractArray ? "pass a one-dimensional Vector" : "wrap a single element as [x]")
    end
    size = f_meta.size
    if size !== nothing && length(elems) > size
        _validation_error(operation, model, field, "holds at most $size elements (size = $size), got $(length(elems))")
    end
    base = f_meta.base_field
    base_check = _value_check(base)   # #1859: once per array, not per element
    for (i, el) in enumerate(elems)
        value isa AbstractString && el !== nothing && continue   # literal text: the formatter types it
        if el isa Union{AbstractArray, Tuple} && !(el isa AbstractString)
            _validation_error(operation, model, field, "element $i is a $(typeof(el)): an ArrayField holds a one-dimensional array")
        end
        if (el === nothing || ismissing(el)) && !base.null
            _validation_error(operation, model, field, "element $i is null, and the base field does not allow null elements";
                              suggestion="declare the element field with null = true")
        end
        _validate_field_value(model, "$field[$i]", base, base_check, el, operation)
    end
    return true
end

function _validate_json_value(model::PormGModel, field::String, value::Any, operation::String)
    if value isa Union{AbstractDict, AbstractVector, NamedTuple, Bool, Integer, AbstractFloat}
        return true
    elseif value isa AbstractString
        try
            Models.format_json_sql(value)
            return true
        catch e
            _formatter_refusal(e, operation, model, field; suggestion="pass a valid JSON string, Dict, Vector, or scalar value")
        end
    else
        _type_mismatch_error(operation, model, field, value, "a valid JSON value (Dict, Vector, String, Number, Bool)"; suggestion="serialize to a JSON string or use a Dict/Vector")
    end
end

function _validate_binary_value(model::PormGModel, field::String, value::Any, operation::String)
    # Raw bytes, or a String taken as its UTF-8 code units (#296). The string form is what keeps a
    # column that used to render as TEXT writable without an app edit, and it agrees byte-for-byte
    # with the `convert_to(col, 'UTF8')` cast the PostgreSQL migration applies to the old data.
    if value isa AbstractVector{UInt8} || value isa AbstractString
        return true
    end
    _type_mismatch_error(operation, model, field, value, "raw bytes (Vector{UInt8}) or a String stored as its UTF-8 code units";
                         suggestion="for a hex or Base64 string, decode it first with hex2bytes(s) or base64decode(s)")
end

# Byte count for a BinaryField value, matching what the DDL CHECK measures on each backend.
# `ncodeunits` is the UTF-8 byte length of a String — deliberately NOT `length`, which counts
# characters and was the pre-#296 behavior this fixes.
_binary_byte_length(value::AbstractVector{UInt8})::Int = length(value)
_binary_byte_length(value::AbstractString)::Int = ncodeunits(value)

# The text a text field's `max_length` is measured against: the text `format_text_sql` will write
# (#868). A String is that text already; an integer or a date/time is written as its base-10 or ISO
# text (#860), which is the length the column holds, so it is measured too. `nothing` means there is
# no one text to measure: a field with another formatter, or a value `format_text_sql` refuses, which
# `_format_single` reports with its own typed error. A `Bool` is one of those (#876) — it has no
# single text — and needs its own method only because `Bool <: Integer` would reach the one below,
# whose formatter call would raise that refusal here, as a length check, instead.
_written_text(f_meta, value::AbstractString) = value
_written_text(f_meta, value::Bool) = nothing
_written_text(f_meta, value::Union{Integer, Date, DateTime, ZonedDateTime, Time}) =
    f_meta.formatter === Models.format_text_sql ? Models.format_text_sql(value) : nothing
_written_text(f_meta, value) = nothing

# One write value, checked to be a single value before it binds — every writer, both backends, so
# they all raise alike (#672 bulk_insert/bulk_update, #712 create/update/get_or_create/
# update_or_create and bulk_copy).
# Only a text-like field lets a collection through validation (`format_text_sql` maps a `Vector`
# element-wise, for `__in`), and no column stores one faithfully: PostgreSQL binds it as one array
# parameter (stored as `{"a","b"}` text), and SQLite expands it into extra `?` placeholders.
const _CollectionValue = Union{AbstractArray, Tuple, AbstractDict, NamedTuple}
_single_value(value, ::AbstractString, ::AbstractString) = value
# A type's text and name through a static call (#1599 layer 7). `typeof` of a value narrowed to a union of abstract
# types is inferred as a union of `Type{<:…}`, which `string` and `nameof` dispatch on at run time, with no compiled
# target in a trimmed image. A value's type is always a `DataType`, so each is called at that type; the open arm keeps
# any other `Type` as before. The text is what interpolating the type printed. What Base's printing of a parametric
# type does inside `string` is Base's, not claimed here.
@noinline _type_text(@nospecialize(T))::String = T isa DataType ? string(T) : _type_text_other(T)
@noinline _type_text_other(@nospecialize(T))::String = string(T)
@noinline _type_name(@nospecialize(T))::Symbol = T isa DataType ? nameof(T) : _type_name_other(T)
@noinline _type_name_other(@nospecialize(T))::Symbol = nameof(T)

# The collection method named and unspecialized (#1599 layer 7): `_refuse_collection` narrows an untyped cell to
# `_CollectionValue`, a union of abstract types, which no specialized signature compiles for.
function _single_value(@nospecialize(value::_CollectionValue), field::AbstractString, op::AbstractString)
  throw(InvalidValueError("The value is a $(_type_text(typeof(value))): a column holds a single value, not a collection.",
                          :type; op = op, field = field))
end

# The fields whose formatter turns a collection into ONE value: a `JSONField` serializes it to one
# JSON string, a `BinaryField` wraps a `Vector{UInt8}` as one blob, an `ArrayField` prints it as one
# array literal (#28). The binary half is keyed on the
# field struct, so `ImageField`/`FileField` (`"BLOB"`, but they hold path text) are not among them.
function _takes_collection(f_meta::Models.sRelationalColumn)   # #2081
  referenced = Models.value_field(f_meta)
  return referenced !== f_meta && _takes_collection(referenced)
end
_takes_collection(f_meta) = _is_json_field(f_meta) || _is_binary_field(f_meta) || _is_array_field(f_meta)

# The write path's format step, used at every bind site. The raw value is checked BEFORE the
# formatter for every other field (#716): `format_text_sql` maps a collection element-wise, so an
# element it cannot format — `[1.5, 2.5]`, `["a", nothing]`, a tuple — crashed there first, as a raw
# `MethodError` that named no field. The formatted value is checked AFTER it too (#712), which is what
# lets a `JSONField` vector through: it is one string by then.
# A NUL in the formatted text is refused here too (#951), so a write names its field — and, through
# `_bulk_cell_error`, its row; the execution funnels refuse it again for filters and raw params.
# Checked after the formatter, on what would actually bind: a `BinaryField`'s `PormGBytes` passes,
# an `ArrayField` literal is checked whole. A `JSONField` value carries its NUL as the escape
# `\u0000`, which `format_json_sql` refuses itself (#954).
#
# This is the single-write funnel that locates a formatter's refusal (#971): the formatter knows the
# reason, this knows the field, and the refusal carries both as data — no funnel re-reads its text.
#
# `conn` is the connection the value is written to (#1348): the formatter is the one the value binds
# through there (`_write_formatter`). Without one it is the one every engine but MySQL writes; the callers
# that pass none never reach MySQL (`bulk_copy`) or only compare the text (the `returning` key match).
#
# #1599 layer 7: the value arrives untyped (`SQLObjectQuery.insert`'s `Any`, a bulk row's cell), so the
# keyword call takes it unspecialized, and `_format_single_at` hands it to the body at its concrete type,
# as `_validate_field_value_at` does for the value checks. The full fixture entry's `create` stopped at
# this keyword call in a trimmed image. The two facts the body needs from the field, its write formatter
# and whether it takes a collection, are read here, once per field type, so the body is compiled once
# per value type rather than once per field and value type (a split on both compiled 406 bodies and
# about 9,000 verifier rows). Reading them first changes nothing: neither can raise.
function _format_single(f_meta, field::AbstractString, @nospecialize(value), op::AbstractString; conn = nothing)
  if f_meta isa Models.sRelationalColumn   # #2081: a key binds as the field it ends in, an integer one as it always did
    referenced = Models.value_field(f_meta)
    referenced === f_meta && return _format_single_at(f_meta.formatter, false, field, value, op)
    return _format_key_value(referenced, field, value, op, conn)
  end
  # #1877: the PostgreSQL period table's refusal names the field, as the formatter's does below.
  written = try
    _written_value(f_meta, conn, value)
  catch e
    e isa InvalidValueError && throw(with_location(e; op = op, field = field))
    rethrow()
  end
  return _format_single_at(_write_formatter(f_meta, conn), _takes_collection(f_meta), field, written, op)
end

@noinline _format_key_value(@nospecialize(referenced), field::AbstractString, @nospecialize(value), op::AbstractString, @nospecialize(conn)) =
  _format_single(referenced, field, value, op; conn = conn)

@noinline function _format_single_at(@nospecialize(formatter), takes::Bool, field::AbstractString,
                                     @nospecialize(value), op::AbstractString)
  value isa String && return _format_single_value(formatter, takes, field, value, op)
  value isa Int64 && return _format_single_value(formatter, takes, field, value, op)
  value isa Float64 && return _format_single_value(formatter, takes, field, value, op)
  value isa Bool && return _format_single_value(formatter, takes, field, value, op)
  value isa SubString{String} && return _format_single_value(formatter, takes, field, value, op)
  value isa Dates.Date && return _format_single_value(formatter, takes, field, value, op)
  value isa Dates.DateTime && return _format_single_value(formatter, takes, field, value, op)
  value isa Dates.Time && return _format_single_value(formatter, takes, field, value, op)
  value isa TimeZones.ZonedDateTime && return _format_single_value(formatter, takes, field, value, op)
  value isa Decimals.Decimal && return _format_single_value(formatter, takes, field, value, op)
  value isa UUIDs.UUID && return _format_single_value(formatter, takes, field, value, op)
  value isa Int32 && return _format_single_value(formatter, takes, field, value, op)
  value isa Nothing && return _format_single_value(formatter, takes, field, value, op)
  value isa Missing && return _format_single_value(formatter, takes, field, value, op)
  return _format_single_other(formatter, takes, field, value, op)
end
# Any other value: one dynamic call, on the value.
@noinline _format_single_other(@nospecialize(formatter), takes::Bool, field::AbstractString, @nospecialize(value),
                               op::AbstractString) =
  _format_single_value(formatter, takes, field, value, op)

# The body. `takes` is `_takes_collection(f_meta)`: what `_refuse_collection` asks of the field.
function _format_single_value(@nospecialize(formatter), takes::Bool, field::AbstractString, value, op::AbstractString)
  value isa _CollectionValue && !takes && _single_value(value, field, op)
  formatted = try
    Models.apply_formatter(formatter, value)   # #1599 layer 7: at the formatter's type, not through the slot
  catch e
    e isa InvalidValueError && throw(with_location(e; op = op, field = field))
    rethrow()
  end
  return _checked_formatted(formatted, field, op)
end

# The formatted value's checks at its concrete type (#1599 layer 7). `Models.apply_formatter` returns what
# the formatter returns, untyped (its open arm calls any callable), so a check on it dispatched at run time,
# and the trimmed full fixture entry stopped at `_single_value(::Int64, ::String, ::String)`, then at
# `_contains_nul(::Int64)`. One arm per type a formatter returns for a written value (the value types
# `_format_single_at` walks, a binary payload, an array literal); anything else takes one dynamic call.
@noinline function _checked_formatted(@nospecialize(formatted), field::AbstractString, op::AbstractString)
  formatted isa String && return _checked_formatted_value(formatted, field, op)
  formatted isa Int64 && return _checked_formatted_value(formatted, field, op)
  formatted isa Float64 && return _checked_formatted_value(formatted, field, op)
  formatted isa Bool && return _checked_formatted_value(formatted, field, op)
  formatted isa SubString{String} && return _checked_formatted_value(formatted, field, op)
  formatted isa Dates.Date && return _checked_formatted_value(formatted, field, op)
  formatted isa Dates.DateTime && return _checked_formatted_value(formatted, field, op)
  formatted isa Dates.Time && return _checked_formatted_value(formatted, field, op)
  formatted isa TimeZones.ZonedDateTime && return _checked_formatted_value(formatted, field, op)
  formatted isa Decimals.Decimal && return _checked_formatted_value(formatted, field, op)
  formatted isa UUIDs.UUID && return _checked_formatted_value(formatted, field, op)
  formatted isa Int32 && return _checked_formatted_value(formatted, field, op)
  formatted isa Nothing && return _checked_formatted_value(formatted, field, op)
  formatted isa Missing && return _checked_formatted_value(formatted, field, op)
  formatted isa PormGBytes && return _checked_formatted_value(formatted, field, op)
  formatted isa PormGArrayLiteral && return _checked_formatted_value(formatted, field, op)
  return _checked_formatted_other(formatted, field, op)
end
@noinline _checked_formatted_other(@nospecialize(formatted), field::AbstractString, op::AbstractString) =
  _checked_formatted_value(formatted, field, op)

# A single value (#712), with no NUL in it (#951), in that order.
function _checked_formatted_value(formatted, field::AbstractString, op::AbstractString)
  formatted = _single_value(formatted, field, op)
  _contains_nul(formatted) && throw(InvalidValueError(
    "The value contains a NUL character (\\0). " * NUL_REFUSAL_REASON, :nul; op = op, field = field))
  return formatted
end

# #1348: what a write binds a field's value through on `conn`. A `DurationField` column is its
# microseconds on MySQL (a BIGINT, #1130 phase 2b), so a write binds what a filter binds, the
# value-representation table's formatter (`value_formatter(CInterval(), conn)`); on PostgreSQL and
# SQLite that is the field's own text. Narrowed to durations: for every other kind but a float (below) the
# field's formatter is already what the column stores, and an array's (`ArrayFormatter`) is not the table's.
#
# #2054: a `FloatField` write binds the shortest text of the double. Chosen here and not stored on the field, whose
# formatter also says "a number" to every reader that compares it with `format_number_sql`, and formats its filters.
_write_formatter(f_meta::Models.sRelationalColumn, conn) = _key_write_formatter(f_meta, conn)   # #2081
_write_formatter(f_meta::Models.sRelationalColumn, ::Nothing) = _key_write_formatter(f_meta, nothing)
function _key_write_formatter(f_meta::Models.sRelationalColumn, conn)
  referenced = Models.value_field(f_meta)
  return referenced === f_meta ? f_meta.formatter : _write_formatter(referenced, conn)
end
_write_formatter(f_meta, conn) = f_meta isa Models.sDurationField ? value_formatter(CInterval(), conn) :
  f_meta isa Models.sFloatField ? Models.format_float_sql : f_meta.formatter
_write_formatter(f_meta, ::Nothing) = f_meta isa Models.sFloatField ? Models.format_float_sql : f_meta.formatter
# #1877: the value a write formats on `conn`. A `DurationField` duration takes the backend's rule first
# (`_written_duration`, `value_repr.jl`): on PostgreSQL the period table, which refuses a sub-microsecond count the server
# would round silently. The formatter stays the field's own, so the formatter walk keeps calling it statically.
_written_value(f_meta::Models.sRelationalColumn, conn, @nospecialize(value)) = _key_written_value(f_meta, conn, value)   # #2081
_written_value(f_meta::Models.sRelationalColumn, ::Nothing, @nospecialize(value)) = _key_written_value(f_meta, nothing, value)
function _key_written_value(f_meta::Models.sRelationalColumn, conn, @nospecialize(value))
  referenced = Models.value_field(f_meta)
  return referenced === f_meta ? value : _written_value(referenced, conn, value)
end
_written_value(f_meta, conn, @nospecialize(value)) =
  f_meta isa Models.sDurationField ? _written_duration(conn, value) :
  f_meta isa Models.sTimeField ? _written_time(conn, value) :   # #2005: refused where the column would round it
  f_meta isa Models.sDecimalField ? _written_decimal(value) : value
_written_value(f_meta, ::Nothing, @nospecialize(value)) = f_meta isa Models.sDecimalField ? _written_decimal(value) : value
# A float written to a `DecimalField` is the decimal its shortest text spells, which is what the width check measured
# (`_normalized_numeric_string`). `1.1f0` passed that check as `1.1` and was bound as its widened double,
# `1.1000000238418579`, which SQLite stored whole in a column of three decimal places. Not every `AbstractFloat`: a
# `Decimals.Decimal` is one, and binds itself. NaN and the infinities pass as they are, to the check that refuses them.
function _written_decimal(@nospecialize(value))
  value isa Union{Float16,Float32,Float64} && !isfinite(value) && return value
  value isa Float64 && return Models.float_decimal_text(value)
  value isa Union{Float16,Float32} && return Models.float_decimal_text(Models.float_decimal_value(value))
  value isa BigFloat && return string(value)
  return value
end

# Every expression `update` writes into its SET clause as SQL (#1320): an `F` expression, a function,
# a joined-copy or CTE column and a scalar `Subquery`. `Value(x)` is not one: it wraps a literal, and
# `update` writes `x` (`update()` unwraps it before validating).
const _SetExpression = Union{SQLTypeF,SQLTypeFunction,SQLTypeJoined,SQLTypeCTE,SubqueryObject}

# Named and unspecialized (#1599 layer 7): the bulk error pass hands an untyped cell, which `_refuse_expression_value`
# narrows to the abstract families below; a method specialized on one of them is no compileable signature, so the call
# dispatched at run time, with no compiled target in a trimmed image.
_expression_noun(@nospecialize(x::Union{SQLTypeF,SQLTypeFunction})) = "an F expression or a SQL function"
_expression_noun(@nospecialize(x::SQLTypeJoined)) = "a joined column"
_expression_noun(@nospecialize(x::SQLTypeCTE)) = "a CTE column"
_expression_noun(@nospecialize(x::SubqueryObject)) = "a subquery"

# #1283 — the refusal of an SQL expression where a value is written: every writer but `update`, which
# writes one into its SET clause as SQL. One text for `_validate_field_value` (step 4) and the bulk
# writers' depuration pass, which runs the bare formatter first and would otherwise report its
# `MethodError` instead. Names the expression's type, never the expression. `value` unspecialized (#1599 layer 7,
# #1694): the bulk error pass hands an untyped cell, and the call specialized on it had no compiled target in a
# trimmed image (a failing row raised `MethodError(_refuse_expression_value, …)` in place of its refusal).
function _refuse_expression_value(model::PormGModel, field::AbstractString, @nospecialize(value), operation::AbstractString)
  value isa _SetExpression || return nothing
  expr_type = _type_name(typeof(value))
  _validation_error(String(operation), model, String(field),
    "$(_expression_noun(value)) ($(expr_type)) is not a value: `update` writes one into the column as SQL, and $(operation) takes values only";
    suggestion = "write the value itself, or write the row and then set the column with filter(…).update(\"$(field)\" => expression)",
    kind = :type)
end

# The raw-value half on its own, for a caller that runs the bare formatter to find the failing cell
# (the bulk writers' `_depuration_values_bulk_insert`), so it raises this refusal rather than its own.
# `value` unspecialized, as `_refuse_expression_value`'s is (#1599 layer 7): the bulk error pass hands an untyped cell.
function _refuse_collection(f_meta, field::AbstractString, @nospecialize(value), op::AbstractString)
  value isa _CollectionValue && !_takes_collection(f_meta) && _single_value(value, field, op)
  return nothing
end

"""
    validate_field_data(model::PormGModel, field::String, value::Any, operation::String; allow_primary_key::Bool = true,
                        allow_generated::Bool = false)

Validates that a value is compatible with the model field definition before SQL generation.
Checks:
1. Field existence in model.
2. Primary key modification protection (disabled if allow_primary_key is false).
3. Nullability, and the value's type for its field.
4. Max length for CharFields (characters) and BinaryFields (bytes).
5. An integer field's range: 32 bits for an `IntegerField`, 0 to 32767 and 0 to 2147483647 for the two
   positive ones, 64 bits for the rest (kind `:range`).
6. DecimalField width: total digits (`max_digits`), fractional digits (`decimal_places`) and whole
   digits (`max_digits - decimal_places`), as Django's `DecimalValidator` checks (#761).

Returns `true` if valid. An unknown field **name** throws an `UnknownFieldError` (#462); every
other rejection — a bad **value**, a protected primary key, a many-to-many relation, a generated
column (#1032) — throws an `InvalidValueError` (#231; was `ErrorException`).
An SQL expression (an `F` expression, a SQL function, a `Joined` or `CTE` column, a `Subquery`) skips
the value checks under `update`, which writes it into the statement as SQL (#1320); under any other
operation it is refused as an `InvalidValueError` of kind `:type` (#1283).
"""
function validate_field_data(model::PormGModel, field::String, @nospecialize(value), operation::String; allow_primary_key::Bool = true,
                             allow_generated::Bool = false)
    f_meta = _validate_field_name(model, field, operation; allow_primary_key = allow_primary_key,
                                  allow_generated = allow_generated)
    return _validate_field_value_at(model, field, f_meta, value, operation)
end

# The value checks at the value's concrete type (#1599 layer 7, #1694). A write's values come out of
# `SQLObjectQuery.insert::OrderedDict{String,Any}`, so every call into `validate_field_data` offers an
# untyped value: under the JIT that was one dynamic dispatch per value, and in a `juliac --trim` image
# a `MethodError` on the keyword call, since nothing was compiled for the value type it met (the full
# fixture entry's `create` stopped there). `validate_field_data` takes the value unspecialized, so its
# keyword call resolves to one compiled method, and this walk hands the value on at its type: one arm
# per type a written value commonly is (the set `_format_literal_value` walks for a filter's value),
# each the same call. Any other value takes one dynamic call behind `@noinline`, so nothing is refused.
# `f_meta` is #1604's `AnyField`, and `_validate_field_value` has one method, so the call splits on it.
# #1859: the walk takes the column's check (`_value_check`), decided by the caller: once per column by the bulk writers,
# once per value here for a single-row write.
_validate_field_value_at(model::PormGModel, field::String, f_meta, @nospecialize(value), operation::String) =
  _validate_field_value_at(model, field, f_meta, _value_check(f_meta), value, operation)
@noinline function _validate_field_value_at(model::PormGModel, field::String, f_meta, check::_ValueCheck,
                                            @nospecialize(value), operation::String)
  value isa String && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa Int64 && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa Float64 && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa Bool && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa SubString{String} && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa Dates.Date && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa Dates.DateTime && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa Dates.Time && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa TimeZones.ZonedDateTime && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa Decimals.Decimal && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa UUIDs.UUID && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa Int32 && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa Nothing && return _validate_field_value(model, field, f_meta, check, value, operation)
  value isa Missing && return _validate_field_value(model, field, f_meta, check, value, operation)
  return _validate_field_value_other(model, field, f_meta, check, value, operation)
end
# `f_meta` unspecialized too: the call dispatches at run time on the value either way, and a field split
# here compiled one dynamic call per `AnyField` member (58 verifier rows on the full fixture entry).
# #1859: an isbits argument of a dynamic call is boxed, so the `_ValueCheck` allocated 16 bytes per cell here (every
# value of a type the walk names no arm for: a `Millisecond` in a `DurationField` column, measured with Profile.Allocs).
# It crosses as its `UInt8` code instead, whose boxes Julia preallocates, and is rebuilt on the other side.
@noinline _validate_field_value_other(model::PormGModel, field::String, @nospecialize(f_meta), check::_ValueCheck,
                                      @nospecialize(value), operation::String) =
  _validate_field_value_code(model, field, f_meta, UInt8(Integer(check)), value, operation)
_validate_field_value_code(model::PormGModel, field::String, f_meta, code::UInt8, value::Any, operation::String) =
  _validate_field_value(model, field, f_meta, _ValueCheck(code), value, operation)

"""
    validate_value(model, field::AbstractString, value) -> the value as PormG formats it for binding

Check `value` for `model`'s `field` exactly as a write checks it, without writing anything, and
return the value as PormG formats it for binding (`validate_value(M.Driver, "dob", Date(1960, 3, 21))`
returns `"1960-03-21"`). Otherwise it raises the same error that
`M.Model.objects.create(field => value)` raises for that field: the same type, with the same `kind`
and the field named.

The checks are the write path's own, run in its order:

1. The field-name and value checks of `validate_field_data`.
2. The bind-time formatting that `create`, `update` and the bulk writers run on every value.
3. The parameter bind of the engine the model is bound to, which has refusals of its own (an
   integer wider than 64 bits, or an `ArrayField` value on SQLite). This step runs the engine's
   parameter encoding (PostgreSQL's text for a byte string, for example) and discards its output.

So a check added to the write path is in this one too. This includes:

- an unknown field name (`UnknownFieldError`) or a many-to-many relation;
- NULL in a NOT NULL field;
- a value of the wrong type, out of range, or over `max_length` or a decimal's width;
- a malformed UUID, date or time;
- a collection where a column holds one value;
- a NUL character in text;
- a value the engine cannot bind.

`create`'s rules apply: a primary key may be given, and a generated column may not. `update`
also refuses a primary key. It checks values, not expressions: `update` writes an `F` expression,
a SQL function, a `Joined` column or a `Subquery` into the statement as SQL and resolves the names
inside it when the statement is built, so a double's `update` passes such a value through without
calling this. `create` does not
accept one, and neither does this: for any field, both raise an `InvalidValueError` of kind `:type`
that names the field and says `update` writes expressions (#1283). `update` writes `Value(x)` as `x`,
while this refuses a `Value` as `create` does, so a double's `update` unwraps it before calling this.

What it does **not** check is what only the database knows: uniqueness, foreign keys, `CHECK`
constraints, and a row's other fields. It sends nothing. It needs the model's connection key to be
registered, as every query does, but not a live database: a key registered with
`Configuration.register_offline` is enough. Use it in a test double that stands in for `objects`,
so the double refuses what PormG refuses (#1239).
"""
function validate_value(model::PormGModel, field::AbstractString, value)
  name = String(field)
  validate_field_data(model, name, value, "validate_value"; allow_primary_key = true)
  return _with_connection(object(model)) do _, connection, _
    # Formatted for the engine the model is bound to, as `create` formats it (a duration is its
    # microseconds on MySQL, #1348).
    formatted = _format_single(model.fields[name], name, value, "validate_value"; conn = connection)
    # The engine's bind, as `create` runs it, for the refusals that live there; its output is discarded.
    add_parameter!(get_parameter(connection), formatted)
    return formatted
  end
end

# `validate_field_data`, split at the seam between what depends on the field alone and what depends
# on the value (#704). The bulk writers run the name half once per column and the value half once per
# cell: repeating the name half per cell cost a linear `field_names` scan and two dict lookups for
# every one of a 100k-row frame's 800k cells. Together the two halves are `validate_field_data`,
# check for check and message for message, so every other caller is unchanged.

# Steps 1–2: the checks that depend only on `field`. Returns the field struct the value half reads.
function _validate_field_name(model::PormGModel, field::String, operation::String; allow_primary_key::Bool = true,
                              allow_generated::Bool = false)
    if haskey(model.fields, field) && Models.is_many_to_many_field(model.fields[field])
        _validation_error(operation, model, field, "many-to-many relations are not physical columns"; suggestion="use the many-to-many manager add, remove, clear, or set methods")
    end

    # 1. Field existence
    #
    # #462: an unknown field NAME is not a bad value, so it does not go through
    # `_validation_error`'s `InvalidValueError` — it raises `UnknownFieldError`, which is what
    # `docs/src/api.md` promises and what every other unknown-name site in `src/` already does,
    # `get_or_create`/`update_or_create` (object_manager.jl) and the bulk writers included. Same
    # funnel as the read path (`_unknown_field`), so a typo in `create()` reads exactly like a typo
    # in `filter()` — minus the reverse accessors, which are not writable columns.
    if !(field in model.field_names)
        throw(_unknown_field(model, field; include_accessors = false))
    end
    
    f_meta = model.fields[field]
    
    # 2. Primary key protection
    if !allow_primary_key && f_meta.primary_key
        _validation_error(operation, model, field, "primary keys cannot be modified in this operation")
    end

    # 2b. A generated column (#1032). PostgreSQL computes it and refuses a value for it, so it is
    # refused here, by name, on every write path that reaches this check — before a statement is
    # built. `allow_generated` is for the read-only use of a name, `bulk_insert(returning = …)`.
    if !allow_generated && Models.is_generated_field(f_meta)
        _validation_error(operation, model, field,
            "it is a generated column, computed by PostgreSQL from " *
            "$(join(f_meta.generated_from, ", ")) and never written";
            suggestion = "leave it out: PostgreSQL fills it on every insert and update")
    end

    return f_meta
end

# Steps 3–9: the checks on one value, given the field struct `_validate_field_name` returned and the check its column
# takes (`_value_check`, #1859: decided by the caller, once per column in a bulk write).
_validate_field_value(model::PormGModel, field::String, f_meta, value::Any, operation::String) =
  _validate_field_value(model, field, f_meta, _value_check(f_meta), value, operation)
function _validate_field_value(model::PormGModel, field::String, f_meta, check::_ValueCheck, value::Any,
                               operation::String)
    # 3. Nullability check
    if !f_meta.null && (value === nothing || ismissing(value))
        _validation_error(operation, model, field, "null values are not allowed")
    elseif value === nothing || ismissing(value)
        return true
    end

    # 4. An SQL expression (an `F` expression, a function) is not a value. `update` writes one into
    #    its SET clause as SQL, so its check ends here; every other writer binds values only, where it
    #    reached the field's formatter and raised a raw `MethodError` naming no field (#1283). Django
    #    refuses an `F()` the same way ("F() expressions can only be used to update, not to insert");
    #    PormG refuses every function too, a column reference or not. A joined or CTE column and a
    #    `Subquery` are SQL in the same way (#1320): skipped, they reach the SET branch, whose type
    #    checks (#1279, #1297) read them as they read an `F` expression.
    if value isa _SetExpression
        operation == "update" && return true
        _refuse_expression_value(model, field, value, operation)
    end

    # #2081: a key to a column of another type holds that field's values, so its length, width and protocol are read there.
    if check !== _VC_INTEGER && f_meta isa Models.sRelationalColumn
        return _validate_field_value_at(model, field, Models.value_field(f_meta), check, value, operation)
    end

    # 5. Type validation for numeric fields.
    #    #1859: the arm is the column's check, decided once (`_value_check`), in the order these predicates had.
    if check === _VC_INTEGER
        _integer_past_int64(value) || _validate_integer_value(model, field, value, operation)
        _validate_integer_range(model, field, f_meta, value, operation)
    elseif check === _VC_DECIMAL
        _validate_decimal_value(model, field, value, operation)
    elseif check === _VC_FLOAT
        _validate_float_value(model, field, value, operation)
    elseif check === _VC_DATE
        _validate_date_value(model, field, value, operation)
    elseif check === _VC_TIME
        _validate_time_value(model, field, value, operation)
    elseif check === _VC_DURATION
        _validate_duration_value(model, field, value, operation)
    elseif check === _VC_DATETIME
        _validate_datetime_value(model, field, value, operation)
    elseif check === _VC_DECIMAL_LIKE
        _validate_decimal_value(model, field, value, operation)
    elseif check === _VC_UUID
        _validate_uuid_value(model, field, value, operation)
    elseif check === _VC_BOOLEAN
        _validate_boolean_value(model, field, value, operation)
    elseif check === _VC_JSON
        _validate_json_value(model, field, value, operation)
    elseif check === _VC_NETWORK
        _validate_network_value(model, field, f_meta, value, operation)
    # The last two are tested on the STRUCT, as `_value_check` decides them (`BinaryField`'s type is "BLOB" and
    # `ArrayField`'s "ARRAY", which no arm above takes): `_validate_field_value` is compiled per field type, and a struct
    # test folds there, so no other field compiles their arms. A test of `check` would compile them for every field.
    elseif _is_binary_field(f_meta)
        _validate_binary_value(model, field, value, operation)
    elseif _is_array_field(f_meta)
        # Every check below is a scalar's, so the whole of an array's validation is here, and it
        # returns: the column-level checks (max_length, the decimal width) are the ELEMENTS', run per
        # element through this same function against the base field.
        return _validate_array_value(model, field, f_meta, value, operation)
    end

    # 6. Max length validation.
    #
    #    For a BinaryField the bound is a BYTE count (#296), and it applies to byte vectors too —
    #    the AbstractString-only branch below would let a Vector{UInt8} past unchecked and would
    #    measure a String in characters, neither of which matches the DDL CHECK the column carries.
    if _is_binary_field(f_meta) && f_meta.max_length !== nothing   # the struct test folds per field type (above)
        byte_length = _binary_byte_length(value)
        if byte_length > f_meta.max_length
            _validation_error(operation, model, field, "max_length is $(f_meta.max_length) bytes, but the provided value is $(byte_length) bytes")
        end
    #    For text fields it is a CHARACTER count of the text written, so an integer or a date is
    #    measured as its text, not skipped (#868). A CharField with no max_length (nothing) is
    #    unlimited (TEXT), so skip the check rather than comparing length against nothing.
    elseif hasfield(typeof(f_meta), :max_length) && f_meta.max_length !== nothing &&
           (text = _written_text(f_meta, value)) !== nothing
        if length(text) > f_meta.max_length
            written = value isa AbstractString ? "" : " (the $(typeof(value)), written as text)"
            _validation_error(operation, model, field, "max_length is $(f_meta.max_length), but the provided value has length $(length(text))$written")
        end
    end
    
    # 7–9. DecimalField width — Django's three `DecimalValidator` bounds, in its order (#761).
    if check === _VC_DECIMAL && hasfield(typeof(f_meta), :max_digits) && hasfield(typeof(f_meta), :decimal_places)
        whole_digits, decimal_places = _decimal_digit_counts(value)

        # 7. Total digits.
        digit_count = whole_digits + decimal_places
        if digit_count > f_meta.max_digits
            _validation_error(operation, model, field, "max_digits is $(f_meta.max_digits), but the normalized numeric value uses $digit_count digits")
        end

        # 8. Fractional digits.
        if decimal_places > f_meta.decimal_places
            _validation_error(operation, model, field, "decimal_places is $(f_meta.decimal_places), but the normalized numeric value uses $decimal_places fractional digits")
        end

        # 9. Whole digits. Without it `DecimalField(5, 2)` let `1234.5` through: 5 digits in total and
        #    1 fractional both fit, 4 whole ones do not. PostgreSQL then refused it as a driver
        #    `numeric field overflow`, and SQLite stored it — a cell #648's read parser cannot rebuild.
        max_whole = f_meta.max_digits - f_meta.decimal_places
        if whole_digits > max_whole
            _validation_error(operation, model, field, "max_digits - decimal_places is $max_whole, so at most $max_whole digits fit before the decimal point, but the normalized numeric value uses $whole_digits")
        end
    end

    return true
end
