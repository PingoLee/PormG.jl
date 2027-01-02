# ── Field-validation throw funnel (#239) ────────────────────────────────────
# Every failure in this file is one category: the caller got a field CONSTRUCTOR argument wrong —
# a kwarg of the wrong type, an out-of-range `max_length`, a `default` that violates the field's
# own contract, a malformed `choices`, or a field type that cannot serve as a primary key. So a
# call site changes only `ArgumentError(` → `_fielderr(` and lands on `FieldValidationError`.
# It lives here rather than in `querybuilder/error_funnels.jl` because it is used by exactly this
# file — that is the placement rule stated in that file's header. The constructor applies `_emsg`, so
# messages degrade correctly off-TTY without a second wrap.
#
# NOT for value coercion: `Models.format_*_sql` raises `InvalidValueError`, because there the
# caller is inserting a bad *value* rather than defining a bad *field*. Where a constructor calls
# one of those helpers on a `default=` (UUIDField/JSONField/DurationField), it re-raises as
# FieldValidationError so the whole constructor surface reports one category.
_fielderr(msg::AbstractString) = FieldValidationError(msg)

# #420, the declaration-time arm of the reverse-accessor separator rule. The registration funnel
# `_reverse_accessor_for` in `Models.jl` sees more than this can — derived accessors, which no
# constructor can know about — but it does not run until `set_models`, so on its own it reports the
# name from a file away from where the user wrote it. This reports at the field. (Neither is the
# whole rule: `_register_many_to_many_relation!` re-checks at the write, for an accessor
# `_relation_from_many_to_many` derives without passing through the funnel.)
#
# Until #420, `related_name` was the one relation kwarg with no shape validation at all: `pk_field`,
# `source_field` and `target_field` have all gone through `format_fild_name` since #317, and
# `related_name` lands in the very same path namespace they do.
#
# `FieldValidationError` rather than the funnel's `ModelDefinitionError`, per this file's one-category
# rule above: here the caller got a field CONSTRUCTOR argument wrong. Both are `<: DefinitionError`,
# so a `catch DefinitionError` covers either route.
function _validate_related_name(related_name, field_type::AbstractString)::Union{String, Nothing}
  related_name === nothing && return nothing
  name = String(related_name)
  _illegal_accessor_name(name) &&
    throw(_fielderr("$(field_type): the 'related_name' \e[4m\e[31m$(name)\e[0m cannot contain " *
                    "\e[1m__\e[0m or \e[1m@\e[0m, nor end with \e[1m_\e[0m. " *
                    "$(_accessor_illegality_reason(name))"))
  return name
end

# ── BinaryField `default=` helpers (#296) ───────────────────────────────────
# `_binary_default_bytes` is handed to `validate_default`, which only calls it when the value is
# not already `Union{Vector{UInt8}, Nothing}` — so it normalizes the other byte-vector spellings
# (`codeunits`, reinterpreted buffers, views) into a plain `Vector{UInt8}`. It throws rather than
# returning a wrong type: before #296 `validate_default` did not re-check its converter's result,
# and that hole let a `Vector{UInt8}` through into a `Union{String,Nothing}` field, surfacing as a
# raw `MethodError` outside the error taxonomy. #631 closed the hole itself — `validate_default`
# now re-checks — so this throw is no longer the only thing standing between here and a
# `MethodError`. It stays because throwing HERE keeps the message below, which names the byte
# spellings; the generic re-check can only say that the converter returned the wrong type.
#
# `BinaryField` rejects non-byte defaults itself, before calling `validate_default`, so that this
# message survives — `validate_default`'s `catch` replaced it until #1968, and still replaces a non-PormG exception.
# Composes the MESSAGE, not the exception: the call sites throw `_fielderr(...)` themselves, which
# is the convention `test_docs_error_type_drift.jl` pins — a helper that merely maps a message to a
# type is an alias, not an abstraction, and hiding the `throw` inside invites the mirror-image
# mistake at a returning funnel.
function _binary_default_message(value)::String
  # A String gets the extra sentence: it is the near-miss worth explaining, because the write path
  # DOES accept one and the two plausible readings (its own bytes vs. a decoded encoding) disagree.
  hint = value isa AbstractString ?
    " A String is not accepted here because its meaning is ambiguous — pass " *
    "`Vector{UInt8}(codeunits(s))` for the text's own bytes, or `hex2bytes(s)` / " *
    "`base64decode(s)` to store the decoded payload." : ""
  return "BinaryField: 'default' must be a Vector{UInt8} or nothing, got $(typeof(value)).$hint"
end

function _binary_default_bytes(value)
  value isa AbstractVector{UInt8} && return collect(UInt8, value)
  throw(_fielderr(_binary_default_message(value)))
end

# ── Text `default=` policy (#612) ───────────────────────────────────────────
# One policy for every plain-text field. Before #612 the accepted spelling was decided by whichever
# converter lambda each constructor happened to carry, which split the family FIVE ways for the same
# keyword — and the two extremes were both wrong:
#
#   `parse(String, x)`  TextField, EmailField, FileField, ImageField. DEAD CODE: `parse(String, …)`
#                       has no method, so the converter could never run. Every non-`String` default
#                       was refused, blaming the value's type for what was a missing conversion.
#   `string(x)`         URLField, SlugField. The opposite failure — `string` has a method for
#                       everything, so nothing was ever refused: `URLField(default = :nope)` stored
#                       `"nope"`, and `URLField(default = CharField())` stored `"CharField()"`.
#   an inline ladder    CharField. The only one that was right, and written where nothing could
#                       reuse it.
#
# `String(x)`, not `string(x)` (#598): `string` is the IDENTITY for a `LazyString`, so the `string`
# spelling only ever produced a `String` because the field structs' `Union{String, Nothing}` slot
# re-converts on the way in. Normalizing here means the concrete type is decided at the seam rather
# than two frames later, which is the shape `_str_or_nothing` and the #603 constructors follow.
#
# `Integer` rides through as its decimal text — not new latitude, but CharField's own
# `default isa Int && (default = string(default))`, generalized off `Int64`. `Bool` is excluded
# deliberately, exactly as CharField excluded it: `true` in a text column is far likelier to be a
# mistake than an intent, and `"true"` is not a useful thing to have stored silently.
#
# Called DIRECTLY rather than handed to `validate_default`, which is why the message below is the
# one the user sees. `validate_default` wrapped its converter in a `catch` that replaced any message
# with "Expected type: Union{Nothing, String}" (since #1968 only a non-PormG exception's) — accurate before #612, misleading now that
# an `Integer` is accepted, and it is the layer whose relabelling hid the dead `parse` for this
# long. Nothing here can throw from inside a slow call, so the #472 `InterruptException` carve-out
# that `catch` exists for has nothing to guard.
#
# `UUIDField` and `JSONField` are deliberately NOT routed here: `format_uuid_sql` / `format_json_sql`
# validate the value's SHAPE, a stronger contract than this one, and both were measured already
# clean for every `AbstractString` spelling.
function _default_string(field_type::AbstractString, value)
  value === nothing && return nothing
  value isa AbstractString && return String(value)
  value isa Integer && !(value isa Bool) && return string(value)
  throw(_fielderr("$(field_type): 'default' must be a String, an Integer or nothing, got $(typeof(value))."))
end

# ── Integer width keywords (#614) ───────────────────────────────────────────
# `max_length` is declared `::Int` on four field structs (`Union{Int, Nothing}` on `sBinaryField`),
# and the guards in front of those slots were written to match the ANNOTATION rather than the
# concept: `max_length isa Int`. That is the same concrete-where-abstract naming #614 found in
# `format2int64`, one keyword over, and the refusal it produced said something that was simply not
# true — `CharField(max_length = Int32(50))` was rejected with "The max_length must be an integer".
#
# Every integer width keyword goes through here: the five `max_length` sites (#614) and, since #646,
# `DecimalField`'s `max_digits` / `decimal_places`. Those two, and `BinaryField`'s String branch,
# went through `validate_default(x, Int, …, format2int64)` instead, and that pairing is wrong on a
# 32-bit build: `format2int64` returns `Int64`, `Int === Int32` there, so #631's result re-check
# refused a valid width as "a PormG bug" — and spelling `Int64` instead lets an out-of-range width
# reach the `::Int` slot as a raw `InexactError`. Converting to `Int` HERE, inside the `try`, is what
# makes the word size irrelevant.
#
# `strings = true` is how a site keeps the numeric-String spelling it already took — `CharField`,
# `URLField`, `SlugField`, `BinaryField` and `DecimalField` opt in, `PasswordField` (integer only)
# does not. It replaced a bare `parse(Int, …)` pre-step at three sites, which let a non-numeric
# String escape as a raw `ArgumentError`. It is `parse(Int, …; base = 10)` behind #773's grammar
# (#780 — a `0x`/`0b`/`0o` prefix and `"+ 8"` are refused, where the bare parser read them), with its
# two failures told apart by exception type: `OverflowError` gets the range message (on either word
# size), anything else "not a number". NOT `tryparse(BigInt, …)`, which looks equivalent and is not:
# GMP skips interior whitespace, so `"8 8"` parsed as a width of 88 (caught in review). Nothing here
# makes a new spelling legal at a site that did not already take it; `BinaryField` still maps a
# digit-free String to `nothing` before calling in.
#
# `Bool` is excluded exactly as `_default_string` excludes it: `Bool <: Integer`, so without the
# carve-out `max_length = true` would silently become a one-character column.
#
# Called directly rather than through `validate_default` — same reason as `_default_string`. These
# messages name the keyword and the type that arrived; `validate_default`'s `catch` replaced them with
# "Expected type: Int64" until #1968 (it keeps a `PormGError`'s text now), the wording this fix exists to stop producing.
function _int_kwarg(field_type::AbstractString, name::AbstractString, value; strings::Bool = false)
  # The bound is `Int`'s, which is word-size dependent, so the message names both ends rather than
  # asserting a width (#646). The value is an argument, not captured: `value` is reassigned below, and
  # a closure capturing a reassigned variable boxes it (`Core.Box`, an `Any` to every use, #1697).
  throw_out_of_range(v) = throw(_fielderr("$(field_type): '$(name)' is out of range, got $(v) " *
                                          "(it must fit in an Int, $(typemin(Int)) to $(typemax(Int)))."))
  if strings && value isa AbstractString
    # Base 10 only (#780), on #773's grammar: a `0x`/`0b`/`0o` prefix is refused by name, and a
    # spelling outside `is_base10_number` (`"+ 8"`, which `parse(Int, …; base = 10)` still reads) is
    # "not a number". A width declared as `"0x10"` was a 16-character column before.
    has_non_decimal_prefix(value) &&
      throw(_fielderr("$(field_type): '$(name)' must be written in base 10, got $(repr(value)) (a 0x, 0b or 0o prefix is not accepted)."))
    is_base10_number(value) ||
      throw(_fielderr("$(field_type): '$(name)' must be an Integer or a numeric String, got $(repr(value))."))
    value = try
      parse(Int, value; base = 10)
    catch e
      (e isa InterruptException || e isa StackOverflowError) && rethrow()   # #472
      # `OverflowError` is a well-formed number too wide for `Int`; anything else is not a number.
      e isa OverflowError && throw_out_of_range(value)
      throw(_fielderr("$(field_type): '$(name)' must be an Integer or a numeric String, got $(repr(value))."))
    end
  end
  (value isa Integer && !(value isa Bool)) ||
    throw(_fielderr("$(field_type): '$(name)' must be an Integer$(strings ? " or a numeric String" : ""), got $(typeof(value))."))
  try
    return Int(value)
  catch e
    # The `try` is not decoration: `Int(big(2)^70)` and `Int(typemax(UInt64))` raise `InexactError`,
    # which would leave the field constructor as a raw `InexactError` — outside the #231/#239
    # taxonomy. (This helper is called DIRECTLY, not through `validate_default`, so #631's
    # return-type re-check does not cover it; the sibling hole that comment describes is closed,
    # this one is still guarded here.)
    (e isa InterruptException || e isa StackOverflowError) && rethrow()   # #472
    throw_out_of_range(value)
  end
end

# ── Common keyword handling (#260) ──────────────────────────────────────────
# Every field constructor used to open with the same four blocks copy-pasted: an `accepted` Set, an
# unexpected-keyword `@warn` loop, a `get(kwargs, :x, default)` per keyword, and a type guard per
# keyword. Across the 27 constructors that existed then (26 now — #408 retired `AutoField`) that was
# 27 accepted-sets, 27 warn loops, 254 extractions and 187 guards — roughly a fifth of this file, and
# the reason a single wording fix had to be applied by hand in 26 places (which is how three
# different messages for the same check arose).
#
# `_common_kwargs` does all four jobs once and returns the extracted values.
#
# ## Defaults are NOT uniform — this is the part that bites
#
# Four keywords carry a different default in some constructors, so each constructor's row in
# `_FIELD_KWARG_SPECS` states its overrides rather than assuming the majority:
#
#     unique       true in IDField, OneToOneField
#     db_index     true in IDField, OneToOneField, SlugField, ForeignKey
#     editable     true in CharField, PasswordField, FileField, UUIDField, URLField, SlugField, JSONField,
#                  GenericIPAddressField, CIDRField, ArrayField
#     primary_key  true in IDField                 (absent = the constructor does not accept it)
#
# Stating them in the row makes each deviation visible, where previously it hid inside a
# `get(kwargs, …)` line identical to its neighbours. `test_field_kwargs_equivalence.jl` pins every
# constructor's resulting struct against a frozen snapshot, so a flipped default fails loudly instead
# of silently.
#
# The rows are a table rather than keyword arguments at each call site (#1333) so the accepted set
# can be asked for without building a field: the Django importer drops the options a PormG
# constructor does not take before it calls it (`_accepted_field_kwargs`), since the constructor now
# refuses them.
#
# ## Contract: accepted keyword NAMES are frozen
#
# `Model_to_str` generates model files that reload through this kwargs form (see the round-trip seam
# at `Models.jl`'s `Model(name; fields...)`), so this helper may reorganize validation but must never
# rename, add or drop an accepted keyword.
#
# #516 was the first deliberate exception, and it is what the contract is FOR. `on_update`, `deferrable`
# and `initially_deferred` were dropped from `ForeignKey`/`OneToOneField` — and because generated
# files reload through this form, dropping them into the warn-and-ignore arm that existed then
# would have loaded an old generated file as a quietly different model (the #501 silent-drop shape).
# So the names stay recognized here for the sole purpose of REFUSING them with their own reason, the
# way #408 retired `AutoField`. `_RETIRED_FK_KWARGS` is that refusal. #1334 is the second:
# `IDField`'s `auto_increment`, refused by `_reject_retired_idfield_kwargs`. Deleting an accepted
# keyword without such a refusal is still forbidden.
#
# ## A keyword a constructor does not accept is refused (#1333)
#
# It used to be warned about and dropped, and a dropped keyword can be a schema the user declared and
# did not get: `BigIntegerField(primary_key = true)` built a table with no primary key. Now it raises
# `FieldValidationError`, typos included — nobody can tell that `nul = true` was not meant to change
# the column. `_SCHEMA_NEUTRAL_FIELD_KWARGS` is the one exception, keywords that cannot reach the
# DDL on any field; they keep the warning.
#
# ## Validation order (deliberate)
#
# Common keywords validate first (in `_COMMON_FIELD_KWARGS` order), then the constructor's declared
# Booleans, then constructor-specific checks (`validate_default`, `max_length`, …). Pre-#260 each
# constructor interleaved these ad hoc, so when a call has SEVERAL invalid keywords, the one
# reported first may differ from before. The raised type is `FieldValidationError` either way.
#
# In a row, `bools` declares the constructor's own Boolean keywords with their defaults — they get
# the same extraction and guard treatment. `extra` lists keywords the caller validates itself
# (`max_length`, `choices`, `on_delete`, …), which are accepted but passed through untouched.
# `exclude` drops a common keyword a constructor genuinely does not take (`PasswordField` has no
# `unique`, `db_index` or `default`).
const _COMMON_FIELD_KWARGS = (:verbose_name, :unique, :blank, :null, :db_index, :db_column, :default,
                              :db_default, :editable)

# The engines a `db_default` can be pinned to, in the order a normalised NamedTuple lists them.
# ORDER IS LOAD-BEARING: `(postgres = "x", sqlite = "y")` and `(sqlite = "y", postgres = "x")` are
# NOT `==` in Julia, so without a canonical order two identical declarations would compare unequal
# in `_model_to_str_general`'s struct diff (emitting a spurious kwarg) and in the column IR
# (planning a migration that changes nothing).
# `:mysql` is appended (#1130 phase 4c), so a tuple over the first two normalises as it always did.
const _DB_DEFAULT_ENGINES = (:postgres, :sqlite, :mysql)

"""
    DbDefault

The type of a `db_default` slot: a portable `String`, a `NamedTuple` pinning the expression per
engine, or `nothing`. See [`_db_default_kwarg`](@ref) for why the pin is encoded in the value's type
rather than in a second slot.

The slot is **appended last** on every struct that has it, and that placement is load-bearing rather
than lazy: ten of the 23 declare `default::Union{String, Nothing}`, so a `db_default` sitting beside
it would type-check if the two positional arguments were ever swapped. Appending also means no
existing positional argument moves, which is what `Models.field_without_db_column` (it rebuilds a
field by walking `1:fieldcount(T)`) and every hand-written constructor call depend on.
"""
const DbDefault = Union{String, NamedTuple, Nothing}

# The field types that refuse a `default=` of their own, so a refused literal `db_default` cannot be
# redirected there (#1033). `SearchVectorField` refuses one because a stored `tsvector` literal is
# rewritten by PostgreSQL (#1021).
const _NO_LITERAL_DEFAULT_FIELDS = ("SearchVectorField",)

# #1033: refuse a pinned `db_default` the schema reader would read back as a LITERAL. The live column
# then compiles to a `LiteralDefault` and the declaration to an `ExpressionDefault`, which
# `_defaults_equal` keeps apart on purpose (#475) — so `makemigrations` planned `SET DEFAULT` on every
# run (a full table rebuild on SQLite), `migrate()` never reported "nothing pending" and `check`
# flagged the column, forever. The judgement is `_db_default_read_back`, the reader's own cleaner run
# on the declared text: a separate classifier here would drift from the reader, and the drift is the
# defect.
#
# Refused rather than converged, deliberately (decided on #1033): `default = <value>` already renders
# the same `DEFAULT` clause and reads back as the same `LiteralDefault`, and it is the spelling
# `inspectdb` writes for such a column. Accepting a second spelling for one fact is the choice
# `db_default`'s docs (#496) avoid.
function _refuse_literal_db_default(field_type::AbstractString, engine::Symbol, sql::AbstractString,
                                    probe_kwargs::NamedTuple = NamedTuple())
  read_back = _db_default_read_back(sql, engine, field_type)
  read_back isa _ExpressionDefault && return nothing
  head = "$field_type: 'db_default' for `$engine` is a literal value, $(repr(String(sql))), not an " *
         "expression. The database stores it as a value and PormG reads it back as one, so the " *
         "column would never match this declaration and every `makemigrations` would plan it again (#1033)."
  if read_back === nothing
    # The reader's "no default" is `NULL`, or a literal this column type cannot hold (a SQLite blob
    # column with a text default) — two different mistakes, so two different messages.
    uppercase(_pg_strip_trailing_casts(canonical_db_default(sql))) == "NULL" && throw(_fielderr(
      "$head `NULL` is no default at all: omit `db_default`, or pass `$engine = nothing`."))
    throw(_fielderr("$head It is not a value a $field_type can hold either, so it reads back as no " *
                    "default at all: omit it, or declare the value the field accepts as `default`."))
  end
  field_type in _NO_LITERAL_DEFAULT_FIELDS && throw(_fielderr(
    "$head A $field_type takes no `default` either, so its column cannot carry a literal database " *
    "default: use an expression, or no default."))
  hint = _literal_default_hint(field_type, read_back, occursin('\'', sql), probe_kwargs)
  throw(_fielderr(hint === nothing ?
    "$head Declare the value as `default` instead, in the form this field accepts: PormG renders that " *
    "as the same `DEFAULT` clause, and it reads back unchanged." :
    "$head Declare it as `default = $hint` instead: PormG renders that as the same `DEFAULT` clause, " *
    "and it reads back unchanged."))
end

# The `default = …` a refused literal `db_default` should be written as, as Julia source, or `nothing`
# when no candidate builds. Every candidate is CHECKED by building the field with it, together with
# the declaration's other keywords (`probe_kwargs`: its `max_length`, its `choices`), so the advice is
# never a value the declared field then refuses. The reader returns text, and which Julia value a
# field takes for it (`"t"` → `true` on a `BooleanField`, `"0"` → `0` on an `IntegerField` but `"0"`
# on a `CharField`, an ISO duration → nothing a `DurationField` parses) is the field's business, not
# the reader's. `quoted` (the declared text held a quote) puts the string reading first, so a quoted
# `'0'` on a text column is suggested as the text it is; a numeric field takes the number first either
# way. A field that needs positional arguments (`ForeignKey`, `ArrayField`) cannot be built this way
# and gets the generic advice.
function _literal_default_hint(field_type::AbstractString, read_back, quoted::Bool,
                               probe_kwargs::NamedTuple = NamedTuple())::Union{String, Nothing}
  sym = Symbol(field_type)
  isdefined(@__MODULE__, sym) || return nothing
  ctor = getfield(@__MODULE__, sym)
  candidates = Any[]
  if read_back isa AbstractString
    text = String(read_back)
    token = lowercase(strip(text))
    if field_type == "BooleanField"
      token in ("t", "true", "1", "y", "yes", "on") && push!(candidates, true)
      token in ("f", "false", "0", "n", "no", "off") && push!(candidates, false)
    end
    parsed = token in ("true", "false") ? (token == "true") :
             _is_sql_literal_token(text) ? something(tryparse(Int64, text), tryparse(Float64, text), Some(nothing)) :
             nothing
    numeric = endswith(field_type, "IntegerField") || field_type in ("FloatField", "DecimalField")
    if field_type == "DecimalField"
      # #1955: an integer as it is, anything else as its text, which a `DecimalField` holds exactly; a `Float64`
      # would declare another value.
      parsed isa Integer && push!(candidates, parsed); push!(candidates, text)
    elseif quoted && !numeric
      push!(candidates, text); parsed === nothing || push!(candidates, parsed)
    else
      parsed === nothing || push!(candidates, parsed); push!(candidates, text)
    end
  else
    push!(candidates, read_back)
  end
  for c in candidates
    built = try
      ctor(; probe_kwargs..., default = c); true
    catch e
      (e isa InterruptException || e isa StackOverflowError) && rethrow()
      false
    end
    built && return c isa Union{Bool, Number} ? string(c) : repr(c)
  end
  return nothing
end

"""
    _db_default_kwarg(field_type, value) -> Union{String, NamedTuple, Nothing}

Validate and normalise a `db_default=` keyword (#496). The VALUE'S TYPE is the engine pin:

  * a `String` asserts the expression renders on **both** engines, and is therefore accepted only
    for the closed vocabulary in `PORTABLE_DB_DEFAULTS`;
  * a `NamedTuple` over `(:postgres, :sqlite)` pins it, and an explicit `nothing` for an engine is
    the deliberate "no database default on this one" opt-out.

Encoding the pin in the type rather than in a second `db_default_engine` slot makes three bad states
unrepresentable instead of validated: an engine with no text, text with no engine, and an unknown
engine name. It also keeps `Model_to_str` free — a NamedTuple interpolates into valid Julia source
and Julia's own `show` escapes the strings inside it, so the round trip needs no new escaper.

Every accepted expression is stored in its [`canonical_db_default`](@ref) form, which is what the
live side is also stored in; that shared normalisation is what makes a column converge with itself.
"""
function _db_default_kwarg(field_type::AbstractString, value; probe_kwargs::NamedTuple = NamedTuple())
  value === nothing && return nothing

  _one(engine, sql) = begin
    sql isa AbstractString || throw(_fielderr(
      "$field_type: 'db_default' entry for `$engine` must be a String or nothing, got $(typeof(sql))"))
    is_valid_db_default_sql(sql) || throw(_fielderr(
      "$field_type: 'db_default' for `$engine` is not a well-formed column default expression: " *
      "$(repr(String(sql))). It is rendered verbatim into DDL, so it may not contain a bare `;` or " *
      "`,`, a `--` or `/*` comment, an unterminated quote, unbalanced parentheses or brackets, an " *
      "`E'…'` string, a backslash right before a quote, a dollar quote or a backtick " *
      "— each of those silently changes the statement around it rather than failing. Quote them " *
      "if they are data (`concat('a;b', x)` and `lower('a,b')` are both fine)."))
    engine === :both || _refuse_literal_db_default(field_type, engine, sql, probe_kwargs)
    return canonical_db_default(sql)
  end

  if value isa AbstractString
    is_valid_db_default_sql(value) || return _one(:both, value)   # reuse the message
    db_default_is_portable(value) || throw(_fielderr(
      "$field_type: db_default = $(repr(String(value))) is not one of the expressions PormG can " *
      "render on every engine ($(join(PORTABLE_DB_DEFAULTS, ", "))), so PormG cannot know which " *
      "engine it is valid on. Name the engine: " *
      "db_default = (postgres = $(repr(String(value))),). A pinned expression renders on that " *
      "engine and raises on the others, so a models file can never emit DDL the database will " *
      "reject. Add an entry for each other engine (`sqlite = …`, `mysql = …`, or `= nothing`) to cover them. " *
      "If the value is text rather than SQL, declare it as `default` instead: `db_default` renders " *
      "its String unquoted, as an expression (#1469)."))
    return canonical_db_default(value)
  end

  if value isa NamedTuple
    ks = keys(value)
    isempty(ks) && throw(_fielderr(
      "$field_type: 'db_default' must name at least one engine, e.g. " *
      "db_default = (postgres = \"now()\",). Pass `nothing` for no database default."))
    for k in ks
      k in _DB_DEFAULT_ENGINES || throw(_fielderr(
        "$field_type: 'db_default' has no engine named `$k`. The engines are " *
        "$(join(("`$e`" for e in _DB_DEFAULT_ENGINES), ", ")); a bare String is the portable " *
        "form."))
    end
    # Normalised in `_DB_DEFAULT_ENGINES` order, and only over the keys actually given — see the
    # constant's comment for why an omitted key must stay omitted rather than become `nothing`.
    present = Tuple(k for k in _DB_DEFAULT_ENGINES if k in ks)
    normalised = NamedTuple{present}(Tuple(
      value[k] === nothing ? nothing : _one(k, value[k]) for k in present))
    all(v -> v === nothing, values(normalised)) && throw(_fielderr(
      "$field_type: 'db_default' declares no expression for any engine — every entry is `nothing`. " *
      "Pass `db_default = nothing` (or omit it) if the column has no database default."))
    return normalised
  end

  throw(_fielderr(
    "$field_type: 'db_default' must be a String (one of $(join(PORTABLE_DB_DEFAULTS, ", "))), a " *
    "NamedTuple naming the engine (e.g. `(postgres = \"now()\",)`), or nothing — got $(typeof(value))"))
end

# #516: the three keywords `ForeignKey`/`OneToOneField` accepted and no renderer ever emitted. Each
# group maps to why the declared value and the emitted DDL were unrelated in BOTH directions — a user
# who wrote `deferrable = true` got `DEFERRABLE` because it is hardcoded, not because they asked, and
# one who left the default got it anyway.
#
# Grouped by REASON rather than one entry per keyword: `deferrable` and `initially_deferred` share an
# explanation, and a field declaring both should read it once instead of twice verbatim.
const _RETIRED_FK_KWARGS = (
  (:on_update,) => "no `ON UPDATE` clause is rendered on either backend",
  (:deferrable, :initially_deferred) =>
      "PostgreSQL emits every foreign-key constraint `DEFERRABLE INITIALLY DEFERRED` regardless " *
      "of what is declared, and SQLite renders no deferrability clause at all",
)

# Refuse a retired keyword with the reason it was retired — see the frozen-names contract above for
# why silence is the wrong failure here. Scoped to the two constructors that accepted them;
# `CharField(deferrable = true)` is refused too, but as a keyword `CharField` never took (#1333).
function _reject_retired_fk_kwargs(field_type::AbstractString, kwargs)
  field_type in ("ForeignKey", "OneToOneField") || return nothing
  # Cheap early-out FIRST. This runs on every `ForeignKey`/`OneToOneField` construction and the
  # answer is almost always "none declared", so the common path must allocate nothing.
  any(g -> any(k -> k in keys(kwargs), first(g)), _RETIRED_FK_KWARGS) || return nothing

  # ALL of them, not the first: a field declaring two retired keywords should take one edit to fix,
  # not one edit per re-run. Iterating `_RETIRED_FK_KWARGS` rather than `keys(kwargs)` keeps the
  # order deterministic for the test that pins this message.
  named = String[]
  reasons = String[]
  for (ks, why) in _RETIRED_FK_KWARGS
    hit = [k for k in ks if k in keys(kwargs)]
    isempty(hit) && continue
    append!(named, ("`$k`" for k in hit))
    push!(reasons, join(("`$k`" for k in hit), ", ") * " — " * why)
  end

  # The tail agrees with the head in number: a message that pluralizes "were removed" and then says
  # "delete the keyword … without it" reads as though only one of the two needs deleting.
  one = length(named) == 1
  throw(_fielderr(
    "$field_type: $(join(named, ", ", " and ")) $(one ? "was" : "were") removed in #516 — " *
    "accepted but never rendered ($(join(reasons, "; "))). The declared " *
    "$(one ? "value" : "values") could not reach the database and $(one ? "was" : "were") not read " *
    "back by either schema reader. Delete the $(one ? "keyword" : "keywords"): the emitted DDL is " *
    "byte-identical without $(one ? "it" : "them"), so this changes no schema and forces no " *
    "migration. If $(one ? "it appears" : "they appear") in a GENERATED models file, PormG wrote " *
    "$(one ? "it" : "them") there from the SQLite catalog — re-run `generate_models_from_db` to " *
    "regenerate, or delete the $(one ? "keyword" : "keywords") by hand. See UPGRADING.md and " *
    "`PormG.upgrade_guide`."))
end

# Each constructor's keyword row (see "Defaults are NOT uniform" above), keyed by its name. A
# NamedTuple rather than a Dict so a constructor's `Val(:Name)` lookup infers its row's concrete type
# and `_common_kwargs` returns a concrete NamedTuple, as it did with keyword arguments at each call
# site. Keys a row may carry:
# `primary_key` (its default; absent = not accepted), `unique`, `db_index`, `editable` (defaults that
# differ from `false`), `bools`, `extra`, `exclude`. `ManyToManyField` is not here: it builds no
# column and validates its own keywords (`_M2M_KWARGS`).
const _FIELD_KWARG_SPECS = (
  IDField = (primary_key = true, unique = true, db_index = true,
    # `db_default` is excluded, and it is FORCED rather than chosen (#496). `sIDField` renders
    # `GENERATED … AS IDENTITY` on PostgreSQL (`Dialect.field_to_column`), and PostgreSQL rejects
    # a column that is both an identity column and carries a `DEFAULT`. Accepting the keyword
    # here would make invalid DDL *declarable*, which is the one outcome #496's design forbids —
    # so `sIDField` has no slot either, and the two agree by construction. The schema readers
    # never populate one for this arm for the same reason (`_integer_key_arm`), and
    # `Migrations.check` keeps its matching carve-out.
    exclude = (:db_default,),
    bools = (generated = true, generated_always = false)),
  ForeignKey = (primary_key = false, db_index = true, bools = (db_constraint = true,),
    extra = (:pk_field, :on_delete, :how, :related_name)),
  OneToOneField = (primary_key = false, unique = true, db_index = true, bools = (db_constraint = true,),
    extra = (:pk_field, :on_delete, :how, :related_name)),
  CharField = (primary_key = false, editable = true, extra = (:max_length, :choices)),
  IntegerField = (;),
  PositiveSmallIntegerField = (;),
  PositiveIntegerField = (;),
  BigIntegerField = (;),
  BooleanField = (;),
  DateField = (bools = (auto_now = false, auto_now_add = false),),
  DateTimeField = (bools = (auto_now = false, auto_now_add = false), extra = (:type,)),
  DecimalField = (primary_key = false, extra = (:max_digits, :decimal_places)),
  EmailField = (;),
  PasswordField = (editable = true, exclude = (:unique, :db_index, :default, :db_default),
    extra = (:max_length,), bools = (auto_hash = true,)),
  FloatField = (primary_key = false,),
  ImageField = (;),
  FileField = (editable = true, extra = (:upload_to, :max_length)),
  TextField = (;),
  TimeField = (;),
  BinaryField = (extra = (:max_length,),),
  DurationField = (;),
  UUIDField = (primary_key = false, editable = true, bools = (auto_add = false,)),
  GenericIPAddressField = (editable = true, bools = (unpack_ipv4 = false,), extra = (:protocol,)),
  CIDRField = (editable = true,),
  SearchVectorField = (extra = (:generated_from, :config, :weights),),
  URLField = (editable = true, extra = (:max_length,)),
  SlugField = (db_index = true, editable = true, extra = (:max_length,)),
  JSONField = (editable = true,),
  ArrayField = (editable = true, extra = (:size,)),
)

const _M2M_KWARGS = (:verbose_name, :through, :related_name, :db_table, :source_field, :target_field)

"""
    _accepted_field_kwargs(field_type) -> Set{Symbol}

The keywords the `field_type` constructor accepts (#1333), read from its `_FIELD_KWARG_SPECS` row
(or `_M2M_KWARGS`) without building a field. Raises for a name that is not a field type.
"""
function _accepted_field_kwargs(field_type::AbstractString)::Set{Symbol}
  field_type == "ManyToManyField" && return Set{Symbol}(_M2M_KWARGS)
  accepted = get(_ACCEPTED_FIELD_KWARGS, field_type, nothing)
  accepted === nothing && _no_field_kwarg_spec(field_type)
  return copy(accepted)   # the caller's own set, as when each call built it
end

# One row's accepted keywords, computed once per row at load time into `_ACCEPTED_FIELD_KWARGS`. The
# row used to be looked up at call time by a name that arrives as a string, which typed it as the union
# of every row's type, so each read of it was a dynamic call (#1599, layer 3).
function _spec_accepted_kwargs(spec::NamedTuple)::Set{Symbol}
  exclude = get(spec, :exclude, ())
  accepted = Set{Symbol}(k for k in _COMMON_FIELD_KWARGS if !(k in exclude))
  haskey(spec, :primary_key) && push!(accepted, :primary_key)
  for k in keys(get(spec, :bools, NamedTuple())); push!(accepted, k); end
  for k in get(spec, :extra, ());                  push!(accepted, k); end
  return accepted
end

const _ACCEPTED_FIELD_KWARGS = Dict{String, Set{Symbol}}(
  String(name) => _spec_accepted_kwargs(spec) for (name, spec) in pairs(_FIELD_KWARG_SPECS))

# A name that is not a field type raises what it always raised (`FieldError`), from the lookup that
# raised it. The `KeyError` after it is never reached: every row has its set.
@noinline function _no_field_kwarg_spec(field_type::AbstractString)
  getfield(_FIELD_KWARG_SPECS, Symbol(field_type))
  throw(KeyError(field_type))
end

# The keywords that may still be passed to a constructor that does not take them, with a warning
# rather than an error (#1333): none of them can reach the DDL of any field, so ignoring one leaves
# the table the user declared.
#
#   * `help_text` — Django's form label; no PormG field takes it.
#   * `verbose_name`, `blank`, `editable`, `choices`, `related_name`, `how` — model-layer only
#     (`Migrations.NON_DB_ATTRS`); a `ManyToManyField` takes none but `verbose_name`/`related_name`.
#   * `auto_now`, `auto_now_add`, `auto_add`, `auto_hash` — PormG computes the value in Julia on
#     write; none is a column default (`NON_DB_ATTRS`, #325, #334).
#   * `upload_to` — `FileField`'s storage path, never stored on the struct.
#   * `unpack_ipv4`, `protocol` — `GenericIPAddressField`'s write-time validation (`NON_DB_ATTRS`).
#   * `size` — `ArrayField`'s bound, checked on write; PostgreSQL does not keep it (`NON_DB_ATTRS`).
#
# `db_index` is in `NON_DB_ATTRS` and is NOT here: it creates an index. Neither are `ManyToManyField`'s
# `through`, `db_table`, `source_field` and `target_field`: they name the join table.
# `test_field_unaccepted_kwargs.jl` fails when an entry here is one `column_spec` reads.
const _SCHEMA_NEUTRAL_FIELD_KWARGS = (:help_text, :verbose_name, :blank, :editable, :choices,
                                      :related_name, :how, :auto_now, :auto_now_add, :auto_add,
                                      :auto_hash, :upload_to, :unpack_ipv4, :protocol, :size)

# #1333: refuse the keywords `field_type` does not accept, ALL of them in one message, and warn about
# the schema-neutral ones. Never names a value (#971): a `default` can be anything.
function _refuse_unaccepted_kwargs(field_type::AbstractString, kwargs, accepted)
  refused = Symbol[]
  for (k, _) in kwargs
    k in accepted && continue
    if k in _SCHEMA_NEUTRAL_FIELD_KWARGS
      @warn "Unexpected parameter for $field_type. It will be ignored: it does not change the schema." field=field_type param=k
    else
      push!(refused, k)
    end
  end
  isempty(refused) && return nothing
  one = length(refused) == 1
  names = join(("`$k`" for k in refused), ", ", " and ")
  msg = "$field_type does not accept $names. $(one ? "It was" : "They were") ignored with a warning " *
        "before (#1333), and a dropped keyword can be a schema the table then does not have."
  if :primary_key in refused
    msg *= " A $field_type column cannot be a primary key: for an integer key the caller supplies, " *
           "declare `IDField(generated = false)`; for a text key, `CharField(primary_key = true, " *
           "max_length = …)` or `UUIDField(primary_key = true)`."
  end
  others = filter(!=(:primary_key), refused)
  if !isempty(others)
    msg *= " Remove $(length(others) == 1 ? "it" : "them"), correct a misspelling, or use a field type that takes " *
           "$(length(others) == 1 ? "it" : "them")."
  end
  msg *= " $field_type accepts: " * join(("`$k`" for k in sort!(collect(accepted))), ", ") * "."
  throw(_fielderr(msg))
end

# #1334: `IDField` accepted `auto_increment`, stored it, and no DDL path read it. On PostgreSQL the
# identity follows `generated`, and SQLite and MySQL render AUTOINCREMENT/AUTO_INCREMENT on every
# `IDField` key, so `IDField(auto_increment = false)` read as "a key the database does not generate"
# and still rendered `GENERATED BY DEFAULT AS IDENTITY`. Refused rather than mapped onto `generated`
# so one keyword controls identity. Like #516, the name stays recognized to give its own reason: a
# generated models file can carry it (inspectdb wrote `auto_increment=false` for some SQLite keys).
function _reject_retired_idfield_kwargs(field_type::AbstractString, kwargs)
  (field_type == "IDField" && :auto_increment in keys(kwargs)) || return nothing
  throw(_fielderr(
    "IDField: `auto_increment` was removed in #1334 — it was stored and never rendered, so the " *
    "keyword changed no column on any engine. For an integer key the caller supplies, declare " *
    "`IDField(generated = false)`: no engine then generates it. `auto_increment = " *
    "true` was the default: delete it. If it appears in a GENERATED models file, re-run " *
    "`generate_models_from_db`, or delete the keyword by hand. See `PormG.upgrade_guide`."))
end

function _common_kwargs(::Val{T}, kwargs) where {T}
  field_type = String(T)
  spec = getfield(_FIELD_KWARG_SPECS, T)
  bools = get(spec, :bools, NamedTuple())
  unique = get(spec, :unique, false)
  db_index = get(spec, :db_index, false)
  editable = get(spec, :editable, false)
  primary_key = get(spec, :primary_key, nothing)
  accepted = _accepted_field_kwargs(field_type)

  _reject_retired_fk_kwargs(field_type, kwargs)
  _reject_retired_idfield_kwargs(field_type, kwargs)
  _refuse_unaccepted_kwargs(field_type, kwargs, accepted)

  _bool(name::Symbol, value) = value isa Bool ? value :
    throw(_fielderr("$field_type: '$name' must be a Boolean, got $(typeof(value))"))
  # #603: `AbstractString`, normalized to `String` on the way out. This one helper gates
  # `verbose_name` and `db_column` on EVERY field constructor, so a `SubString` from a generated
  # model file or a web layer was refused across the whole field surface at once. The return stays
  # concrete so the field structs keep `String` slots and no view reaches the DDL path.
  _str_or_nothing(name::Symbol, value) = value isa Nothing ? value :
    value isa AbstractString ? String(value) :
    throw(_fielderr("$field_type: '$name' must be a String or nothing, got $(typeof(value))"))

  # Read a keyword from kwargs ONLY if this constructor accepts it. An unaccepted keyword that got
  # past the refusal above is a schema-neutral one, warned about there, and must be GENUINELY
  # ignored: consulting kwargs here would turn "warn and ignore" into "warn then throw", making the
  # warning a lie (test_field_kwargs_equivalence.jl pins this). No row excludes a schema-neutral
  # common keyword today, so this is the guard for the row that one day does.
  _take(key::Symbol, default) = key in accepted ? get(kwargs, key, default) : default

  # #496. Extracted HERE rather than by each constructor the way `:default` is, because unlike
  # `default` — whose accepted Julia type varies per field (`Int64`, `Date`, `Vector{UInt8}`, …) —
  # a `db_default` is raw schema text with one contract for every field type. One validator, not 23.
  # The declaration's other accepted keywords ride along so a refused literal's `default = …` hint is
  # checked against the field as declared (its `max_length`, its `choices`), not a bare one (#1033).
  probe_kwargs = NamedTuple(k => v for (k, v) in kwargs if k in accepted && !(k in (:db_default, :default)))
  db_default = _db_default_kwarg(field_type, _take(:db_default, nothing); probe_kwargs)
  # `default` and `db_default` are mutually exclusive, which is a departure from Django and the
  # reason is PormG-specific. Django's `default` never touches DDL, so the two are orthogonal there.
  # PormG's `default` is BOTH rendered into the column definition and filled in Julia on the insert
  # path — so a field carrying both would emit one `DEFAULT` clause while every PormG-written INSERT
  # supplied the other value, and the `db_default` would be exercised only by rows some other client
  # wrote. That is a silent trap, not a feature. Refusing also keeps `_column_default` total: the IR
  # has one `default` slot and never needs a precedence rule.
  if db_default !== nothing && :default in accepted && get(kwargs, :default, nothing) !== nothing
    throw(_fielderr(
      "$field_type: 'default' and 'db_default' cannot both be set. `default` is applied by PormG " *
      "when it writes the row AND rendered into the column definition; `db_default` is applied by " *
      "the database. Declaring both means the database's expression would never be exercised by a " *
      "PormG insert. Keep `default` for a value PormG should write, or `db_default` for one the " *
      "database should compute."))
  end

  common = (
    verbose_name = _str_or_nothing(:verbose_name, _take(:verbose_name, nothing)),
    unique       = _bool(:unique,   _take(:unique,   unique)),
    blank        = _bool(:blank,    _take(:blank,    false)),
    null         = _bool(:null,     _take(:null,     false)),
    db_index     = _bool(:db_index, _take(:db_index, db_index)),
    db_column    = _str_or_nothing(:db_column, _take(:db_column, nothing)),
    editable     = _bool(:editable, _take(:editable, editable)),
    primary_key  = _bool(:primary_key, _take(:primary_key, primary_key === nothing ? false : primary_key)),
    db_default   = db_default,
  )
  # The constructor's own Boolean keywords, same extraction and guard.
  declared = NamedTuple{keys(bools)}(map(k -> _bool(k, get(kwargs, k, bools[k])), keys(bools)))
  return merge(common, declared)
end


struct sIDField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  # Always `true` since #1334: no keyword sets it, and since #1393 nothing reads it to decide a
  # column or a write. `generated` is the fact (`_database_generates`).
  auto_increment::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Int64, Nothing}
  editable::Bool
  type::String
  formatter::Function
  generated::Bool  # the database generates the key: identity, AUTOINCREMENT, AUTO_INCREMENT (#1393)
  generated_always::Bool # New field to indicate GENERATED ALWAYS AS IDENTITY
end

# #1393: the one answer to "may the database generate this column's value?". The DDL reads it on
# every engine (PostgreSQL's identity, SQLite's rowid alias with AUTOINCREMENT, MySQL's
# AUTO_INCREMENT), `Migrations._column_identity` compiles it, and the write paths ask it before
# leaving a key out or allocating one (`QueryBuilder._is_auto_generated_bulk_primary_key`). Here, in
# `Models`, because `Dialect` and `QueryBuilder` are included before `Migrations` and could not name
# it there. SQLite and MySQL generate only a key, so their readers also require `primary_key`, as they
# always did; PostgreSQL's identity is a column fact.
_database_generates(field::PormGField)::Bool = field isa sIDField && getfield(field, :generated)

"""
    IDField(; kwargs...)

A 64-bit integer primary key, generated by the database by default.

`generated` is the keyword that controls identity, on every engine. `generated = true` (the
default) is a key the database generates: `GENERATED BY DEFAULT AS IDENTITY` on PostgreSQL
(`GENERATED ALWAYS AS IDENTITY` with `generated_always = true`), `INTEGER PRIMARY KEY AUTOINCREMENT`
on SQLite, `AUTO_INCREMENT` on MySQL. `generated = false` is a key the caller supplies (a source
system's id): no engine fills it, so an insert without it is refused. On SQLite the column is then
`BIGINT`, because an `INTEGER PRIMARY KEY` is a rowid alias, which SQLite fills with or without
`AUTOINCREMENT` (#1393).

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `primary_key::Bool = true`: Whether this field is the primary key for the table
- `unique::Bool = true`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms (not applicable for ID fields)
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = true`: Whether to create a database index on this field
- `default::Union{Int64, Nothing} = nothing`: Default value for the field (rarely used with a generated key)
- `editable::Bool = false`: Whether the field should be editable in forms (typically false for ID fields)
- `generated::Bool = true`: Whether the database generates the key. `false` declares a key the
  caller supplies, on every engine: `allocate_primary_keys` refuses it, and `bulk_insert` treats a
  blank key as a missing value rather than leaving the column out
- `generated_always::Bool = false`: `GENERATED ALWAYS AS IDENTITY` on PostgreSQL, which refuses an
  explicit key value; a no-op on SQLite and MySQL

`auto_increment` is refused (#1334). It was stored and never rendered on any engine; use
`generated = false` for a key the database does not generate.

# Database Mapping

| Declaration | PostgreSQL | SQLite | MySQL |
|---|---|---|---|
| `IDField()` | `bigint … GENERATED BY DEFAULT AS IDENTITY` | `INTEGER PRIMARY KEY AUTOINCREMENT` | `BIGINT … AUTO_INCREMENT PRIMARY KEY` |
| `IDField(generated_always = true)` | `bigint … GENERATED ALWAYS AS IDENTITY` | same as `IDField()` | same as `IDField()` |
| `IDField(generated = false)` | `bigint PRIMARY KEY UNIQUE NOT NULL` | `BIGINT PRIMARY KEY UNIQUE NOT NULL` | `BIGINT NOT NULL PRIMARY KEY` |

# Examples

```julia
Driver::Models.ModelType = Models.Model(
  driverid = Models.IDField(),
  surname = Models.CharField(max_length = 255)
)

# A key the caller supplies, e.g. copied from another system
Circuit_source::Models.ModelType = Models.Model("circuit_source",
  circuitid = Models.IDField(generated = false),
  name = Models.CharField(max_length = 255)
)
```

# Validation
- All boolean parameters are validated to ensure type safety
- The `verbose_name` must be a String or nothing
- The `default` value, if provided, must be convertible to Int64
- A keyword `IDField` does not accept raises `FieldValidationError` (#1333), except the
  schema-neutral ones listed under *Keywords a field does not accept* in the fields guide
"""
function IDField(; kwargs...)
  (; verbose_name, primary_key, unique, blank, null, db_index, db_column, editable,
     generated, generated_always) =
    _common_kwargs(Val(:IDField), kwargs)

  default = validate_default(get(kwargs, :default, nothing), Union{Int64, Nothing}, "IDField", format2int64)

  return sIDField(
    verbose_name, primary_key, true, unique, blank, null, db_index, db_column, default,
    editable, "BIGINT", format_number_sql, generated, generated_always
  )
end

mutable struct sForeignKey <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Int64, String, Nothing}   # a String for a key to a column that holds no integer (#2081)
  editable::Bool
  to::Union{String, PormGModel, Nothing}
  pk_field::Union{String, Symbol, Nothing}
  on_delete::Union{Function, Nothing}
  how::Union{String, Nothing}  # INNER JOIN, LEFT JOIN, RIGHT JOIN, FULL JOIN used in _build_row_join
  related_name::Union{String, Nothing}
  type::String
  formatter::Function
  db_constraint::Bool
  # Physical parent TABLE this key points at, when `.to` came from introspection (#360). NOT declared
  # API: no constructor kwarg accepts it, `Model_to_str` never emits it, and the migration planner
  # reads it only to resolve the parent table, never as a difference of its own
  # (`Migrations.SCHEMA_ATTRS`, #507). It exists so the inspectdb
  # importers can rewrite `.to` to the target's FINAL, collision-deduped binding before rendering —
  # `uppercasefirst` is lossy (`Driver` and `driver` both produce `Driver`), so the physical table
  # cannot be recovered from `.to` afterwards. Set post-construction; see `_plan_inspectdb_bindings!`.
  #
  # INVARIANT (#390): when set, this is the CANONICAL table name — the spelling the catalog itself
  # uses, not whatever a `REFERENCES` clause happened to say. The planner compares it EXACTLY (case
  # included) through `_fk_targets_equal` (#390), which is only correct while its producers honor that.
  # Three write here, and one of them does NOT:
  #
  #   * the PostgreSQL reader — `cf.relname` from `pg_class`, canonical by construction;
  #   * the SQLite PRAGMA reader — resolves `PRAGMA foreign_key_list`'s REFERENCES spelling through
  #     `Migrations._sqlite_canonical_table_name`, EXCEPT for a parent that is not in `sqlite_master`
  #     at read time (a dangling foreign key, which SQLite permits). That one keeps the REFERENCES
  #     spelling. Self-healing rather than perpetual: the first `migrate` creates the parent and the
  #     next read canonicalizes it;
  #   * `convertSQLToModel(::String)` — since #522 it executes the statement in a throwaway SQLite
  #     file and runs the PRAGMA reader over it. The parent table never exists in that file, so the
  #     resolver falls back to the REFERENCES spelling: for this entry point the outcome is the same
  #     as the regex reader it replaced, and it stays off the live route.
  #
  # A NEW producer that writes a non-canonical name here reintroduces #390's churn.
  to_table::Union{String, Nothing}
  db_default::DbDefault
end

"""
    ForeignKey(to::Union{AbstractString, PormGModel}; kwargs...)

A field that creates a many-to-one relationship to another model, similar to Django's ForeignKey.

The `ForeignKey` field represents a relationship where many records in the current model can reference a single record in the target model. It creates a foreign key constraint in the database and enables efficient querying of related data.

# Required Arguments
- `to::Union{AbstractString, PormGModel}`: The target model that this field references. Can be either:
  - A string with the model name (e.g., "User", "Category")  
  - A direct reference to a PormGModel instance

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `primary_key::Bool = false`: Whether this field is the primary key (rarely used with ForeignKey)
- `unique::Bool = false`: Whether values must be unique (creates a one-to-one relationship if true)
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = true`: Whether to create a database index on this field (recommended for performance)
- `default::Union{Int64, String, Nothing} = nothing`: Default value for the field, a value of the referenced field (its ID, or its text, date or UUID)
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = false`: Whether the field should be editable in forms
- `pk_field::Union{String, Symbol, Nothing} = nothing`: Which field in the target model to reference (defaults to primary key)
- `on_delete::Union{Function, String, Nothing} = nothing`: Action when the referenced object is deleted
- `how::Union{String, Nothing} = nothing`: Join type for queries: `"INNER"`, `"LEFT"`, `"RIGHT"` or `"FULL"`
- `related_name::Union{String, Nothing} = nothing`: Name for the reverse relation
- `db_constraint::Bool = true`: Whether to create a database foreign key constraint
- `db_column::Union{String, Nothing} = nothing`: Map the local FK column to a differently-named physical column (#50). The *referenced* parent column follows `pk_field` (resolved through the parent field's own `db_column` when the target is a resolved model). Defaults to the field name

# Database Mapping
- **PostgreSQL Type**: the type of the field it references (`BIGINT` for any integer, `VARCHAR(n)`, `DATE`, `UUID`, …), with foreign key constraint (#2081)
- **Constraint**: Creates `FOREIGN KEY` constraint linking to target table
- **Index**: Automatically indexed for query performance

# On Delete Options
The `on_delete` parameter controls what happens when the referenced object is deleted:
- `CASCADE`: Delete this object when referenced object is deleted
- `RESTRICT`: Prevent deletion of referenced object if this object exists
- `SET_NULL`: Set this field to NULL (requires `null=true`)
- `SET_DEFAULT`: Set this field to its default value (requires `default` to be set)
- `PROTECT`: Raise an error to prevent deletion
- `DO_NOTHING`: Take no action (may cause database integrity errors)

Omitting `on_delete` is also valid and is the default: PormG then emits no statement for the relation
and renders `ON DELETE NO ACTION`, leaving the reference to the database's own constraint.

The two "requires" above are enforced, not advisory — `set_models` raises `ModelDefinitionError` for a
`SET_NULL` field declared `null=false` or a `SET_DEFAULT` field with no `default` (#287).

# Examples

Basic foreign key relationship:
```julia
Article::Models.ModelType = Models.Model(
    id = IDField()
    title = CharField(max_length=200)
    author = ForeignKey("User")
    category = ForeignKey("Category", on_delete=CASCADE)
)
```

Foreign key allowing NULL values:
```julia
Product::Models.ModelType = Models.Model(
    id = IDField()
    name = CharField(max_length=100)
    category = ForeignKey("Category", null=true, blank=true, on_delete=SET_NULL)
)
```

Multiple foreign keys to the same model — `related_name` is optional, but recommended:
```julia
Message::Models.ModelType = Models.Model(
    id = IDField()
    sender = ForeignKey("User", related_name="sent_messages")
    recipient = ForeignKey("User", related_name="received_messages")
    content = TextField()
)
```

# Related Names and Reverse Relations
- If `related_name` is not specified, PormG derives one and logs it at `@info`
- The derivation counts **every** relation this model declares to that target — `ForeignKey`,
  `OneToOneField` and `ManyToManyField` alike: the lowercase model name when it is the only one,
  `<model>_<field>` for **every** member of a group of two or more (#396)
- A derived name is never written back onto the field, so `related_name` stays `nothing` unless you set it
- The reverse accessor must not match a field name on the model it lands on, or another accessor
  already registered there; either raises `ModelDefinitionError` at `set_models`
- The related name allows querying from the target model back to this model
- If you can't remember the related name, you can type `your_query.objects.related_objects` or `your_model.related_objects` to see all related names

# Database Constraints
- When `db_constraint=true` (default), creates actual foreign key constraints in PostgreSQL
- When `db_constraint=false`, no database constraint is created (useful for legacy databases)
- Database constraints ensure referential integrity but may impact performance

# Validation
- The `to` parameter must be a valid model name or PormGModel instance
- All boolean parameters are validated for type safety
- The `on_delete` parameter is validated against allowed values
- A keyword this field does not accept raises `FieldValidationError` (#1333); `on_update`,
  `deferrable` and `initially_deferred`, retired in #516, name their own reason. Only the
  schema-neutral keywords listed under *Keywords a field does not accept* in the fields guide
  are warned about and ignored

# Notes
- The field stores the value of the referenced object's field: its primary key, or the one `pk_field` names
- The type is found once `set_models` has resolved the target; a target still held as a name counts as an integer key
- Deferrability is not configurable (#516): PostgreSQL emits every foreign-key constraint
  `DEFERRABLE INITIALLY DEFERRED`, and SQLite renders no deferrability clause at all
- No `ON UPDATE` clause is rendered on either backend

# See Also
- Django's ForeignKey documentation for conceptual understanding
"""
function ForeignKey(to::Union{AbstractString, PormGModel}; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, primary_key, db_constraint, db_default) =
    _common_kwargs(Val(:ForeignKey), kwargs)

  default = get(kwargs, :default, nothing)
  pk_field = get(kwargs, :pk_field, nothing)
  on_delete = get(kwargs, :on_delete, nothing)
  how = get(kwargs, :how, nothing)
  related_name = get(kwargs, :related_name, nothing)

  # Validate 'to' parameter
  !(to isa Union{AbstractString, PormGModel}) && throw(_fielderr("The 'to' parameter must be a String or PormGModel"))
  to isa AbstractString && (to = String(to))   # #603

  # Validate boolean parameters

  # Validate default
  default = validate_default(default isa AbstractString ? format_key_default(default) : default, Union{Int64, String, Nothing}, "ForeignKey", format_key_default)

  # Validate optional string parameters
  !(pk_field isa Union{Nothing, AbstractString, Symbol}) &&
    throw(_fielderr("The 'pk_field' must be a String, Symbol, or nothing"))
  on_delete = _get_on_delete_mode(on_delete)
  !(how isa Union{Nothing, AbstractString}) && throw(_fielderr("The 'how' must be a String or nothing"))
  # #603: the guard here already said `AbstractString`, but nothing converted — so a `SubString`
  # passed validation and then died inside `sForeignKey`'s `Union{String,Nothing}` slot with a raw
  # `MethodError`. Same shape as the bulk-filter escape; same fix.
  how isa AbstractString && (how = String(how))
  !(related_name isa Union{Nothing, AbstractString}) && throw(_fielderr("The 'related_name' must be a String or nothing"))
  related_name = _validate_related_name(related_name, "ForeignKey")

  # Resolve db_index based on db_constraint
  db_index = db_index || !db_constraint 
  pk_field = format_fild_name(pk_field)  

  return sForeignKey(
    verbose_name,
    primary_key,
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    to,
    pk_field,
    on_delete,
    how,
    related_name,
    "BIGINT",
    format_number_sql,
    db_constraint,
    nothing,  # to_table — introspection-only breadcrumb (#360), never set from a declaration
    db_default
  )
end

function _get_on_delete_mode(on_delete::Nothing)
  return nothing
end
function _get_on_delete_mode(on_delete::AbstractString)
  raw = strip(on_delete)
  on_delete = uppercase(raw)
  on_delete = replace(on_delete, r"\s+" => "_")
  # Django's callable sentinel, e.g. `models.SET(get_sentinel_user)` (#287). PormG's `on_delete`
  # holds a bare sentinel with nowhere to carry a value, so the callable cannot be represented.
  # Until #287 this fell through to a `contains(…, "SET")` branch that silently discarded the
  # callable and produced a FK emitting the invalid `ON DELETE SET`.
  #
  # This is checked FIRST, before the substring branches: the callable's name is arbitrary text,
  # so `models.SET(protect_sentinel)` matches `contains(…, "PROTECT")` and
  # `models.SET(set_default_team)` matches `contains(…, "SET_DEFAULT")`. Ordering it last made the
  # branch unreachable for exactly the plausible sentinel names and reinstated the silent
  # mistranslation. Safe at the top: no legitimate input contains `(` — introspection emits
  # CASCADE / SET NULL / NO ACTION / RESTRICT / SET DEFAULT, the Django importer emits `models.<NAME>`.
  if occursin(r"\bSET_*\(", on_delete)
    throw(_fielderr("The on_delete value \e[4m\e[31m$(raw)\e[0m is not supported: Django's SET(...) " *
      "sentinel carries a value or callable, which PormG's on_delete cannot represent. Use " *
      "SET_DEFAULT together with a `default=` on the field, or SET_NULL if the column is nullable."))
  elseif contains(on_delete, "CASCADE")
    return CASCADE
  elseif contains(on_delete, "RESTRICT")
    return RESTRICT
  elseif contains(on_delete, "SET_NULL")
    return SET_NULL
  elseif contains(on_delete, "SET_DEFAULT")
    return SET_DEFAULT
  elseif contains(on_delete, "NO_ACTION") || contains(on_delete, "DO_NOTHING")
    return DO_NOTHING
  elseif contains(on_delete, "PROTECT")
    return PROTECT
  else
    throw(_fielderr("The on_delete parameter must be CASCADE, RESTRICT, SET_NULL, SET_DEFAULT, DO_NOTHING or PROTECT"))
  end
end
function _get_on_delete_mode(on_delete::Function)
  # check if the function is one of the valid functions
  check_function = on_delete |> string |> uppercase
  if !(check_function in ["CASCADE", "RESTRICT", "SET_NULL", "SET_DEFAULT", "DO_NOTHING", "PROTECT"])
    throw(_fielderr("The on_delete parameter must be CASCADE, RESTRICT, SET_NULL, SET_DEFAULT, DO_NOTHING or PROTECT"))
  end
  return on_delete
end


mutable struct sManyToManyField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  to::Union{String, PormGModel, Nothing}
  through::Union{String, PormGModel, Nothing}
  related_name::Union{String, Nothing}
  db_table::Union{String, Nothing}
  source_field::Union{String, Nothing}
  target_field::Union{String, Nothing}
  type::String
  formatter::Function
end

"""
    ManyToManyField(to::Union{AbstractString, PormGModel}; kwargs...)

Declare a many-to-many relationship without adding a physical column to the
owning model table. When `through` is omitted, migrations synthesize a join
table with two foreign keys and a composite unique index.

# Keyword Arguments
- `through::Union{String, PormGModel, Nothing} = nothing`: explicit through model; skips auto table synthesis.
- `related_name::Union{String, Nothing} = nothing`: reverse accessor on the target model. Omitted, it is derived like a `ForeignKey`'s — the lowercase model name, or `<model>_<field>` when the model declares two or more relations to that target, many-to-many and foreign key counted together (#396).
- `db_table::Union{String, Nothing} = nothing`: auto-through table name override. Ignored when `through` is given — the join table is then the through model's own table (its `db_table` if it declares one).
- `source_field::Union{String, Nothing} = nothing`: the join key pointing at the source model. With an explicit `through`, it names a **field** on that model and the physical column is resolved from the field's `db_column` (#377); on the auto-synthesized table it names the column directly, since PormG creates it.
- `target_field::Union{String, Nothing} = nothing`: the same, for the target model.

Both pins exist to disambiguate **which** foreign key is which end — required when the through model
has two pointing at the same model, as on a self-relation. A `through` model whose foreign keys simply
map to differently-named columns needs no pin: `db_column` is resolved on its own.
"""
function ManyToManyField(to::Union{AbstractString, PormGModel}; kwargs...)
  _refuse_unaccepted_kwargs("ManyToManyField", kwargs, _accepted_field_kwargs("ManyToManyField"))

  verbose_name = get(kwargs, :verbose_name, nothing)
  through = get(kwargs, :through, nothing)
  related_name = get(kwargs, :related_name, nothing)
  db_table = get(kwargs, :db_table, nothing)
  source_field = get(kwargs, :source_field, nothing)
  target_field = get(kwargs, :target_field, nothing)

  !(to isa Union{AbstractString, PormGModel}) && throw(_fielderr("The 'to' parameter must be a String or PormGModel"))
  to isa AbstractString && (to = String(to))   # #603
  !(verbose_name isa Union{Nothing, AbstractString}) && throw(_fielderr("The 'verbose_name' must be a String or nothing"))
  verbose_name isa AbstractString && (verbose_name = String(verbose_name))   # #603
  !(through isa Union{Nothing, AbstractString, PormGModel}) && throw(_fielderr("The 'through' parameter must be a String, PormGModel, or nothing"))
  through isa AbstractString && (through = String(through))                  # #603
  !(related_name isa Union{Nothing, AbstractString}) && throw(_fielderr("The 'related_name' must be a String or nothing"))
  related_name = _validate_related_name(related_name, "ManyToManyField")
  !(db_table isa Union{Nothing, AbstractString}) && throw(_fielderr("The 'db_table' must be a String or nothing"))
  !(source_field isa Union{Nothing, AbstractString, Symbol}) && throw(_fielderr("The 'source_field' must be a String, Symbol, or nothing"))
  !(target_field isa Union{Nothing, AbstractString, Symbol}) && throw(_fielderr("The 'target_field' must be a String, Symbol, or nothing"))

  return sManyToManyField(
    verbose_name,
    false,
    to,
    through,
    related_name,  # already normalized to String/nothing by `_validate_related_name` (#420)
    # Case-PRESERVING (#59): this used to run through `format_model_name`, which silently lowercased
    # a user-supplied physical through-table name (and, until #317, stripped a leading underscore) — the
    # opposite policy from model-level `db_table`, which carries an arbitrary legacy spelling
    # verbatim. Both seams express the same intent ("this table is called X"), so they now behave the
    # same way. Empty-string-as-unset mirrors `_apply_db_table!`.
    db_table === nothing ? nothing : (isempty(String(db_table)) ? nothing : String(db_table)),
    source_field === nothing ? nothing : format_fild_name(source_field),
    target_field === nothing ? nothing : format_fild_name(target_field),
    "MANYTOMANY",
    identity
  )
end


mutable struct sOneToOneField <: PormGField
  unique::Bool
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Int64, String, Nothing}   # a String for a key to a column that holds no integer (#2081)
  editable::Bool
  to::Union{String, PormGModel, Nothing}
  pk_field::Union{String, Symbol, Nothing}
  on_delete::Union{Function, Nothing}
  how::Union{String, Nothing}  # INNER JOIN, LEFT JOIN, RIGHT JOIN, FULL JOIN used in _build_row_join
  related_name::Union{String, Nothing}
  type::String
  formatter::Function
  db_constraint::Bool
  # See `sForeignKey.to_table` above for why this slot exists and why it is not declared API (#360).
  # It must exist on BOTH structs: since #417 BOTH schema readers emit a `OneToOneField` whenever
  # the foreign key column is also UNIQUE, or is itself the primary key (#409).
  to_table::Union{String, Nothing}
  db_default::DbDefault
end

# The two field types that declare a physical relational column on their OWN table: a foreign key,
# and a one-to-one (which IS a foreign key carrying a UNIQUE constraint). Neither subtypes the other
# — `PormGField` is the only abstract type above them — so `isa sForeignKey` silently misses a
# one-to-one, and `::sForeignKey` throws on one. That single defect was found once per subsystem:
# #408 in the DDL renderer and the planner guard, #409 in the schema readers, #418 in the query
# builder. Spelling the pair ONCE is what stops a fourth.
#
# NOT the same set as a bare `hasfield(typeof(f), :to)`, which also admits `sManyToManyField`. An
# M2M declares no column here — no `pk_field`, no `on_delete`, no `null` — so widening one of these
# gates to that test would trade a `MethodError` for a crash one field access later. When a gate
# genuinely wants "any relation, M2M included", the existing spelling is
# `Models.foreign_keys_in_model`'s: `hasfield(typeof(f), :to)` paired with `!is_many_to_many_field(f)`.
# (`Dialect._is_relational_field` was that bare test, and is gone with #507's column IR.)
#
# The `s` prefix follows the field-struct family this aliases, but it is a `Union`, not a struct:
# `subtypes(PormGField)` never yields it, and `Model_to_str`'s `nameof(typeof(f))[2:end]` constructor-
# name recovery never sees it either. Nothing enumerates field types by prefix, so the parallel
# spelling costs nothing — but do not reach for it where a concrete struct is required.
const sRelationalColumn = Union{sForeignKey, sOneToOneField}

"""
    OneToOneField(to::Union{AbstractString, PormGModel}; kwargs...)

A field that creates a one-to-one relationship to another model, similar to Django's OneToOneField.

The `OneToOneField` represents a strict one-to-one relationship where each record in the current model corresponds to exactly one record in the target model, and vice versa. It's essentially a ForeignKey with a unique constraint that ensures no two records can reference the same target record.

# Required Arguments
- `to::Union{AbstractString, PormGModel}`: The target model that this field references. Can be either:
  - A string with the model name (e.g., "UserProfile", "Settings")  
  - A direct reference to a PormGModel instance

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `primary_key::Bool = false`: Whether this field is the primary key (rarely used with OneToOneField)
- `unique::Bool = true`: Whether values must be unique (always true for one-to-one relationships)
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = true`: Whether to create a database index on this field (recommended for performance)
- `default::Union{Int64, String, Nothing} = nothing`: Default value for the field, a value of the referenced field (its ID, or its text, date or UUID)
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = false`: Whether the field should be editable in forms
- `pk_field::Union{String, Symbol, Nothing} = nothing`: Which field in the target model to reference (defaults to primary key)
- `on_delete::Union{Function, String, Nothing} = nothing`: Action when the referenced object is deleted
- `how::Union{String, Nothing} = nothing`: Join type for queries: `"INNER"`, `"LEFT"`, `"RIGHT"` or `"FULL"`
- `related_name::Union{String, Nothing} = nothing`: Name for the reverse relation
- `db_constraint::Bool = true`: Whether to create a database foreign key constraint
- `db_column::Union{String, Nothing} = nothing`: Map the local column to a differently-named physical column (#50); defaults to the field name

# Database Mapping
- **PostgreSQL Type**: the type of the field it references (`BIGINT` for any integer, `VARCHAR(n)`, `DATE`, `UUID`, …), with unique foreign key constraint (#2081)
- **Constraint**: Creates `FOREIGN KEY` constraint with `UNIQUE` constraint
- **Index**: Automatically indexed for query performance and uniqueness enforcement

# One-to-One Relationship Characteristics
- **Uniqueness**: Each target record can only be referenced by one record in the current model
- **Bidirectional**: The relationship can be traversed in both directions
- **Inheritance**: Often used to extend models without modifying the original table
- **Profile Pattern**: Commonly used for user profiles, settings, or detailed information tables

# On Delete Options
The `on_delete` parameter controls what happens when the referenced object is deleted:
- `CASCADE`: Delete this object when referenced object is deleted
- `RESTRICT`: Prevent deletion of referenced object if this object exists
- `SET_NULL`: Set this field to NULL (requires `null=true`)
- `SET_DEFAULT`: Set this field to its default value (requires `default` to be set)
- `PROTECT`: Raise an error to prevent deletion
- `DO_NOTHING`: Take no action (may cause database integrity errors)

Omitting `on_delete` is also valid and is the default: PormG then emits no statement for the relation
and renders `ON DELETE NO ACTION`, leaving the reference to the database's own constraint.

The two "requires" above are enforced, not advisory — `set_models` raises `ModelDefinitionError` for a
`SET_NULL` field declared `null=false` or a `SET_DEFAULT` field with no `default` (#287).

# Examples

Basic one-to-one relationship (User Profile pattern):
```julia
User::Models.ModelType = Models.Model(
    id = IDField()
    username = CharField(max_length=150, unique=true)
    email = EmailField()
)

UserProfile::Models.ModelType = Models.Model(
    id = IDField()
    user = OneToOneField("User", on_delete=CASCADE)
    bio = TextField(blank=true)
    avatar = ImageField(blank=true)
    birth_date = DateField(null=true, blank=true)
)
```

One-to-one with null values allowed:
```julia
Employee::Models.ModelType = Models.Model(
    id = IDField()
    name = CharField(max_length=100)
    department = CharField(max_length=50)
)

EmployeeSettings::Models.ModelType = Models.Model(
    id = IDField()
    employee = OneToOneField("Employee", null=true, blank=true, on_delete=SET_NULL)
    email_notifications = BooleanField(default=true)
    theme_preference = CharField(max_length=20, default="light")
)
```

Extending a model without modifying it:
```julia
Product::Models.ModelType = Models.Model(
    id = IDField()
    name = CharField(max_length=200)
    price = DecimalField(max_digits=10, decimal_places=2)
)

ProductDetails::Models.ModelType = Models.Model(
    id = IDField()
    product = OneToOneField("Product", on_delete=CASCADE, related_name="details")
    detailed_description = TextField()
    technical_specs = TextField()
    warranty_info = TextField()
)
```

# Database Constraints vs. Unique ForeignKey
The two spellings produce the same physical column:
```julia
# The same column: the referenced key's type, UNIQUE, plus the foreign-key constraint.
user = OneToOneField("User")
user = ForeignKey("User", unique=true)
```

`OneToOneField` is nonetheless the spelling to prefer, for readability and because it is what
**introspection reports** for such a column, on both PostgreSQL and SQLite (#417).

It is a preference, not a requirement. Since #437 the migration planner converges the two spellings
against the same live column — it diffs them attribute by attribute rather than by struct type — so
an existing `ForeignKey(..., unique=true)` declaration needs no rewrite and proposes no migration.
(Before #437 it proposed one on every `makemigrations` as soon as any other column in that table
changed: an `ALTER` that re-rendered the column unchanged, and a full table rebuild on SQLite.)

# Validation
- The `to` parameter must be a valid model name or PormGModel instance
- All boolean parameters are validated for type safety
- The `on_delete` parameter is validated against allowed values
- Uniqueness is automatically enforced at the database level
- A keyword this field does not accept raises `FieldValidationError` (#1333); `on_update`,
  `deferrable` and `initially_deferred`, retired in #516, name their own reason. Only the
  schema-neutral keywords listed under *Keywords a field does not accept* in the fields guide
  are warned about and ignored

# Notes
- Deferrability is not configurable (#516): PostgreSQL emits every foreign-key constraint
  `DEFERRABLE INITIALLY DEFERRED`, and SQLite renders no deferrability clause at all
- No `ON UPDATE` clause is rendered on either backend

# See Also
- Django's OneToOneField documentation for conceptual understanding
- Database normalization principles for when to use one-to-one relationships
"""
function OneToOneField(to::Union{AbstractString, PormGModel}; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, primary_key, db_constraint, db_default) =
    _common_kwargs(Val(:OneToOneField), kwargs)

  default = get(kwargs, :default, nothing)
  pk_field = get(kwargs, :pk_field, nothing)
  on_delete = get(kwargs, :on_delete, nothing)
  how = get(kwargs, :how, nothing)
  related_name = get(kwargs, :related_name, nothing)

  # Validate 'to' parameter
  !(to isa Union{AbstractString, PormGModel}) && throw(_fielderr("The 'to' parameter must be a String or PormGModel"))
  to isa AbstractString && (to = String(to))   # #603

  # Validate boolean parameters

  # Validate default
  default = validate_default(default isa AbstractString ? format_key_default(default) : default, Union{Int64, String, Nothing}, "OneToOneField", format_key_default)

  # Validate optional string parameters
  # #603: these three were `String`-only while `ForeignKey`'s own siblings were already
  # `AbstractString` — one family, two spellings. Aligned on the wider one.
  !(pk_field isa Union{Nothing, AbstractString, Symbol}) && throw(_fielderr("The 'pk_field' must be a String, Symbol, or nothing"))
  !(how isa Union{Nothing, AbstractString}) && throw(_fielderr("The 'how' must be a String or nothing"))
  how isa AbstractString && (how = String(how))
  !(related_name isa Union{Nothing, AbstractString}) && throw(_fielderr("The 'related_name' must be a String or nothing"))
  related_name = _validate_related_name(related_name, "OneToOneField")

  # Resolve on_delete using similar logic as ForeignKey
  on_delete = _get_on_delete_mode(on_delete)

  # Resolve db_index based on db_constraint
  db_index = db_index || !db_constraint
  # Validate pk_field, matching ForeignKey. It is a REFERENCE to a key on the parent model, so
  # `format_fild_name` returns it verbatim since #317 — that is what lets it name a `_id`-style key
  # on a model built by introspection (#50).
  pk_field = format_fild_name(pk_field)

  return sOneToOneField(
    unique,
    verbose_name,
    primary_key,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    to,
    pk_field,
    on_delete,
    how,
    related_name,
    "BIGINT",
    format_number_sql,
    db_constraint,
    nothing,  # to_table — introspection-only breadcrumb (#360), never set from a declaration
    db_default
  )
end

"""
    AutoField(; kwargs...)

**Retired (#408). Use [`IDField`](@ref).** Calling this raises `FieldValidationError`.

`AutoField` was documented as a 32-bit auto-incrementing integer primary key — "INTEGER with SERIAL
auto-increment". It never was one. `Dialect._get_column_type` had no `sAutoField` branch on either
backend, so the field fell through to the `else` and emitted a **`TEXT`** column, on PostgreSQL and
SQLite alike, with no sequence, identity, or `AUTOINCREMENT` behind it. A model keyed on it produced
a text primary key that nothing could allocate, and `makemigrations` could never converge, because
what the field declared and what introspection read back could not agree.

It is retired rather than repaired because repairing it buys almost nothing and costs a whole class
of defect (#409). `IDField` is the only integer key type PormG's introspection reads back, so any
other one is condemned to a perpetual `ALTER` on every `makemigrations`. On SQLite the distinction is
not even physical: `INTEGER PRIMARY KEY` is a 64-bit rowid alias, so an `AutoField` column and an
`IDField` column are byte-identical. The saving was four bytes per row, on one backend, for a type
that had never worked — and the Django importer had already been routed away from it for exactly
these reasons (#399, `DJANGO_AUTO_KEY_TYPES`).

This stub exists so a consuming app fails at the declaration with an actionable message instead of an
`UndefVarError` from a generated models file. It is a pre-publish migration aid and is removed before
the first General-registry release; see the upgrade log (`PormG.upgrade_guide`).

# Migration

```julia
# before
Part_category::Models.ModelType = Models.Model(
    id   = Models.AutoField(),
    name = Models.CharField(max_length = 100)
)

# after
Part_category::Models.ModelType = Models.Model(
    id   = Models.IDField(),
    name = Models.CharField(max_length = 100)
)
```

`IDField` is BIGINT rather than INTEGER, but an existing PostgreSQL table whose key really is
`integer` keeps that column: PormG compares the field's declared `type` slot, not the rendered width.
Two caveats, both covered in the upgrade log — a key that is not an IDENTITY column still attracts an
`ADD GENERATED BY DEFAULT AS IDENTITY` (a pre-existing `:generated` mismatch), and a column a real
`AutoField` created is `text`. PostgreSQL refuses that as an identity column, so the migration
errors; **SQLite does not refuse it** — it rebuilds the table into `INTEGER PRIMARY KEY
AUTOINCREMENT`, which aborts on a non-numeric key and silently renumbers a zero-padded one
(`'0042'` becomes `42`). Re-type such a column by hand.
"""
function AutoField(; kwargs...)
  throw(_fielderr(
    "AutoField was retired in #408 — use IDField() instead. It never rendered an INTEGER column: " *
    "`Dialect._get_column_type` had no branch for it, so it emitted TEXT on both backends with no " *
    "auto-increment, and a model keyed on it could never converge under `makemigrations`. " *
    "IDField is BIGINT and is the only integer key type PormG's introspection reads back. " *
    "See UPGRADING.md and `PormG.upgrade_guide`."))
end

mutable struct sCharField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  max_length::Int
  # #1252: whether `max_length` was passed. The column is `varchar(max_length)` either way; a cast or
  # an `output_field` declares a length only when one was given, so `CharField()` stays unbounded text
  # while `CharField(max_length = 250)` casts to `varchar(250)`. No keyword sets it (`_slot_in_call`).
  max_length_given::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  choices::Union{NTuple{N, Tuple{AbstractString, AbstractString}}, Nothing} where N
  db_default::DbDefault
end


function parse_choices(choices_str::AbstractString)
  # Parse a string into a tuple of tuples. `::AbstractString` because the `CharField` guard admits any
  # AbstractString and used to hand a `SubString` to a `::String`-only method (#602). The regex needs a
  # real `String` — `String(x)`, not `string(x)`, which is the identity for a `LazyString` (#598).
  choices = ()
  pattern = r"\(([^()]+)\)"
  for m in eachmatch(pattern, String(choices_str))
    inner = m.captures[1]
    values = split(inner, ",")
    if length(values) == 2
      key = strip(values[1]) |> string
      value = strip(values[2]) |> string
      choices = (choices..., (key, value))
    else
      throw(_fielderr("Invalid choices format"))
    end
  end
  return choices
end

function count_just_strings(key_value::AbstractString)
  count = 0
  pattern = r"^\s*['\"](.*)['\"]\s*$"
  for line in split(key_value, '\n')
    if occursin(pattern, line)
      count += 1
    end
  end
  return count
end

function return_just_strings(key_value::AbstractString)
  pattern = r"^\s*['\"](.*)['\"]\s*$"
  m = match(pattern, key_value |> String)
  if m !== nothing
    return m.captures[1]
  end  
  return key_value
end

"""
    CharField(; kwargs...)

A field for storing short to medium-length strings, equivalent to PostgreSQL's VARCHAR columns.

The `CharField` is the most commonly used field for storing textual data with a limited length. It maps to a PostgreSQL VARCHAR column and supports validation, indexing, choices, and various constraints. This field is ideal for names, titles, codes, and other string data with known maximum lengths.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `max_length::Int = 250`: Maximum number of characters allowed (1 or greater)
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `db_column::Union{String, Nothing} = nothing`: Map this field to a differently-named physical column (Django `db_column`). Authoritative across DDL, queries, and migrations (#50); defaults to the field name
- `default::Union{String, Nothing} = nothing`: Default value for the field
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `choices::Union{NTuple{N, Tuple{AbstractString, AbstractString}}, Nothing} = nothing`: Restricted set of valid values
- `editable::Bool = true`: Whether the field should be editable in forms

# Length Constraints
- **Minimum**: 1 character
- **Maximum**: bounded by the backend, not by PormG — PostgreSQL's `varchar` accepts up to
  10,485,760 characters and SQLite ignores the declared length entirely
- **Validation**: Automatically enforced at the field level
- **Storage**: Efficient variable-length storage in PostgreSQL

# Examples

Basic string field:
```julia
User::Models.ModelType = Models.Model(
    id = IDField(),
    username = CharField(max_length=150, unique=true),
    first_name = CharField(max_length=50),
    last_name = CharField(max_length=50)
)
```

String field with choices (enumeration):
```julia
Order::Models.ModelType = Models.Model(
    id = IDField()
    status = CharField(
        max_length=20,
        choices=(
            ("1", "Pending"),
            ("2", "Processing"),
            ("3", "Shipped"),
            ("4", "Delivered"),
            ("5", "Cancelled")
        ),
        default="1"
    )
    customer_name = CharField(max_length=200)
)
```

Field with a human-readable label (the column name follows the field name, "sku"):
```julia
Product::Models.ModelType = Models.Model(
    id = IDField(),
    name = CharField(max_length=200),
    sku = CharField(
        max_length=50,
        unique=true,
        verbose_name="Stock Keeping Unit"
    )
    category = CharField(max_length=100, null=true, blank=true)
)
```

Indexed field for performance:
```julia
Article::Models.ModelType = Models.Model(
    id = IDField(),
    title = CharField(max_length=200, db_index=true),
    slug = CharField(max_length=200, unique=true, db_index=true),
    content = TextField()
)
```

# Choices Feature
The `choices` parameter allows you to restrict field values to a predefined set:

```julia
# Define choices as tuples of (value, display_name)
priority_choices = (
    ("low", "Low Priority"),
    ("medium", "Medium Priority"),
    ("high", "High Priority"),
    ("urgent", "Urgent")
)

Task::Models.ModelType = Models.Model(
    id = IDField(),
    title = CharField(max_length=200),
    priority = CharField(max_length=10, choices=priority_choices, default="medium")
)
```

**Choice Format Options:**
1. **Tuple of Tuples**: `(("value1", "Display 1"), ("value2", "Display 2"))`
2. **String Format**: `"(value1, Display 1)(value2, Display 2)"`

# Default Values
- **Static Default**: `default="some_value"`
- **Must Match Choices**: If choices are specified, default must be one of the choice values
- **Length Validation**: Default value must not exceed `max_length`

# Database Column Naming
- **Conventions**: Follow PostgreSQL naming conventions (lowercase, underscores)

# CharField vs TextField
| Feature | CharField | TextField |
|---------|-----------|-----------|
| **Length** | Bounded (`max_length`) | Unlimited |
| **Database Type** | VARCHAR | TEXT |
| **Use Case** | Short strings | Long content |
| **Indexing** | Efficient | Less efficient |
| **Performance** | Fast queries | Slower for large content |

# Migration Considerations
- **Increasing Length**: Safe operation
- **Decreasing Length**: Requires data validation
- **Adding Choices**: Application-level change only
- **Changing Column Name**: the physical column is `db_column` when set, else the field name, and `db_column` is authoritative across DDL, queries and the migration diff (#50). The diff compares physical columns, so renaming the field while `db_column` pins the old name plans nothing. Changing the physical name — renaming an unpinned field, or changing `db_column` — reads as one column gone and another added: interactive `makemigrations` asks whether they are the same field and plans a `RENAME COLUMN` if you say so; otherwise it plans `ADD COLUMN` plus `DROP COLUMN`, which loses the column's data. See *Renaming a field* in the migrations guide

# Notes
- The field uses VARCHAR type which is efficient for short to medium strings
- Choices are validated at the Julia application level, not in the database
- The `editable=true` default makes this field suitable for user input forms
- Database indexing is optional but recommended for frequently queried fields
- Compatible with PostgreSQL's text search and pattern matching features

# See Also
- `TextField` for unlimited length text content
- `EmailField` for email address validation
- Database design best practices for string field sizing
"""
function CharField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, primary_key, db_default) =
    _common_kwargs(Val(:CharField), kwargs)

  max_length = get(kwargs, :max_length, 250)
  default = get(kwargs, :default, nothing)
  choices = get(kwargs, :choices, nothing)

  max_length = _int_kwarg("CharField", "max_length", max_length; strings = true)   # #614, #646
  # No upper bound (#325). The old 255 ceiling was a MySQL-ism — PostgreSQL's `varchar` takes up to
  # 10,485,760 characters and SQLite ignores the declared length. Worse, it was LOSSY on read-back:
  # introspecting a live `varchar(500)` had to retype the column to TextField and drop the length,
  # so the declared model never matched its own table and `makemigrations` churned forever. A future
  # MySQL backend enforces its own limit at render time (#60), not here.
  max_length < 1 && throw(_fielderr("The max_length must be greater than 1"))
  # #612: was an inline `isa Int` coercion plus an `isa AbstractString` guard — correct, but the
  # only correct one in the family and unreachable from the six constructors that needed it. The
  # shared helper is that same ladder, so CharField's accepted set does not move; what moves is
  # that the other plain-text fields now agree with it.
  default = _default_string("CharField", default)
  if !(default isa Nothing) && length(default) > max_length
    throw(_fielderr("The default value exceeds the max_length, but got $(length(default)) and max_length is $(max_length)"))
  end
  if choices isa AbstractString
    choices = parse_choices(choices)
  elseif !(choices isa Union{Nothing, NTuple{N, Tuple{AbstractString, AbstractString}} where N })
    println(choices)
    println(choices |> typeof)
    throw(_fielderr("The 'choices' must be a String or Tuple{Tuple{String,String}}, but got $(choices) ($(typeof(choices)))"))
  end
  if choices !== nothing
    for choice in choices
      if !(choice[1] isa AbstractString)
        throw(_fielderr("Choice values must be strings"))
      end
      if count_just_strings(choice[1]) > max_length
        throw(_fielderr("Choices cannot exceed max_length"))
      end
    end
    if default !== nothing
      valid_defaults = choices isa Vector{String} ? return_just_strings(choices) : [return_just_strings(c[1]) for c in choices]
      if !(default in valid_defaults)
        throw(_fielderr("The default value must be one of the choices"))
      end
    end
  end
  return sCharField(verbose_name, primary_key, max_length, haskey(kwargs, :max_length), unique, blank, null, db_index, db_column, default, editable, "VARCHAR", format_text_sql, choices, db_default)
end

# Whether `slot` of `f` is part of the constructor call that rebuilds it, against `baseline`, the
# zero-argument instance of its type: the slots that differ. Read by `Model_to_str` and by `show`
# (`display.jl`), which both print a field as the call the user would have typed.
_slot_in_call(f::PormGField, baseline::PormGField, slot::Symbol)::Bool = getfield(f, slot) != getfield(baseline, slot)
# #1252: `max_length` is part of the call whenever it was given, the default 250 included, since a
# given length is what a cast declares; `max_length_given` records that and is no keyword of its own.
function _slot_in_call(f::sCharField, baseline::PormGField, slot::Symbol)::Bool
  slot === :max_length_given && return false
  slot === :max_length && return getfield(f, :max_length_given) || getfield(f, :max_length) != getfield(baseline, :max_length)
  return getfield(f, slot) != getfield(baseline, slot)
end


mutable struct sIntegerField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Int64, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    IntegerField(; kwargs...)

A field for storing 32-bit signed integers, equivalent to PostgreSQL's INTEGER columns.

The `IntegerField` stores whole numbers within the 32-bit signed integer range (-2,147,483,648 to 2,147,483,647). It's ideal for counts, quantities, ratings, and other numeric data that doesn't require decimal places or extremely large values.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `default::Union{Int64, Nothing} = nothing`: Default value for the field
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = false`: Whether the field should be editable in forms

# Examples

Basic integer field:
```julia
Product::Models.ModelType = Models.Model(
    id = IDField(),
    name = CharField(max_length=200),
    quantity = IntegerField(default=0),
    price_cents = IntegerField()  # Store price in cents to avoid decimals
)
```

Integer field with constraints:
```julia
User::Models.ModelType = Models.Model(
    id = IDField(),
    username = CharField(max_length=150, unique=true),
    age = IntegerField(null=true, blank=true),
    score = IntegerField(default=0, db_index=true)
)
```

Rating system:
```julia
Review::Models.ModelType = Models.Model(
    id = IDField(),
    product = ForeignKey("Product"),
    rating = IntegerField(default=5),  # 1-5 star rating
    helpful_votes = IntegerField(default=0)
)
```

# Validation and Constraints
- **Range**: -2,147,483,648 to 2,147,483,647, for a value written and for `default`. One outside raises
  `InvalidValueError` (kind `:range`) before any SQL, on every engine; declare a `BigIntegerField` for it
- **Type**: Accepts integers, numeric strings (converted automatically)
- **Default**: Must be an integer or convertible to integer
- **Null**: When `null=true`, accepts NULL values

# Migration Considerations
- **Range Changes**: Changing to BigIntegerField is safe
- **Adding Constraints**: Adding uniqueness or indexes is safe
- **Default Values**: Can be added or modified safely
- **Null Constraints**: Removing null constraint requires data validation

"""
function IntegerField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:IntegerField), kwargs)

  default = validate_default(get(kwargs, :default, nothing), Union{Int64, Nothing}, "IntegerField", format2int64)
  if default !== nothing && !(typemin(Int32) <= default <= typemax(Int32))
    throw(_fielderr("The default value for IntegerField must be between $(typemin(Int32)) and $(typemax(Int32)), got: $default. " *
                    "Declare a BigIntegerField to hold a wider one."))
  end

  return sIntegerField(
    verbose_name, false, unique, blank, null, db_index, db_column, default, editable,
    "INTEGER", format_number_sql, db_default
  )
end

mutable struct sPositiveSmallIntegerField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Int64, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

# Upper bound of a signed 2-byte integer; matches Django's PositiveSmallIntegerField range (0..32767).
const POSITIVE_SMALL_INTEGER_MAX = 32767

"""
    PositiveSmallIntegerField(; kwargs...)

A field for storing small, non-negative whole numbers, equivalent to PostgreSQL's
SMALLINT columns guarded by a `CHECK (col >= 0)` constraint. Mirrors Django's
`PositiveSmallIntegerField`.

Values are restricted to the range 0..32767. On PostgreSQL the column is declared
`smallint`; on SQLite it is declared `SMALLINT` (INTEGER affinity), which preserves
the declared type so the migration engine round-trips the field without drift. The
non-negative constraint is enforced both at construction (rejecting negative
defaults) and at the database level via a `CHECK` constraint. The migration engine
keeps that constraint in sync with the model: on PostgreSQL it is added or dropped
when a column's type transitions into or out of this field, and on SQLite it is
re-derived whenever the table is recreated during an alter.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `default::Union{Int64, Nothing} = nothing`: Default value for the field (must be 0..32767)
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = false`: Whether the field should be editable in forms

# Database Mapping
- **PostgreSQL Type**: SMALLINT + `CHECK ("col" >= 0)`
- **SQLite Type**: SMALLINT (INTEGER affinity) + `CHECK ("col" >= 0)`
- **Range**: 0 to 32767

# Examples
```julia
Standing::Models.ModelType = Models.Model(
    id = IDField(),
    position = PositiveSmallIntegerField(default=1),
    points = PositiveSmallIntegerField(default=0)
)
```
"""
function PositiveSmallIntegerField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:PositiveSmallIntegerField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate default using validate_default, then enforce the non-negative range
  default = validate_default(default, Union{Int64, Nothing}, "PositiveSmallIntegerField", format2int64)
  if default !== nothing && !(0 <= default <= POSITIVE_SMALL_INTEGER_MAX)
    throw(_fielderr("The default value for PositiveSmallIntegerField must be between 0 and $(POSITIVE_SMALL_INTEGER_MAX), got: $default"))
  end

  return sPositiveSmallIntegerField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "SMALLINT",
    format_number_sql, db_default
  )
end

mutable struct sPositiveIntegerField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Int64, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

# Upper bound of a signed 4-byte integer; matches Django's PositiveIntegerField range (0..2147483647).
const POSITIVE_INTEGER_MAX = 2147483647

"""
    PositiveIntegerField(; kwargs...)

A field for storing non-negative whole numbers, equivalent to PostgreSQL's
INTEGER columns guarded by a `CHECK (col >= 0)` constraint. Mirrors Django's
`PositiveIntegerField`.

Values are restricted to the range 0..2147483647. On PostgreSQL the column is
declared `integer`; on SQLite it is declared `INTEGER UNSIGNED` (INTEGER affinity),
which keeps the declared type distinct from `IntegerField` so the migration engine
round-trips the field without drift. On PostgreSQL the introspection layer instead
detects the column's non-negative CHECK constraint to tell the two fields apart.
The non-negative constraint is enforced both at construction (rejecting negative
defaults) and at the database level via a `CHECK` constraint, which the migration
engine adds or drops when a column's type transitions into or out of this field.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `default::Union{Int64, Nothing} = nothing`: Default value for the field (must be 0..2147483647)
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = false`: Whether the field should be editable in forms

# Database Mapping
- **PostgreSQL Type**: INTEGER + `CHECK ("col" >= 0)`
- **SQLite Type**: INTEGER UNSIGNED (INTEGER affinity) + `CHECK ("col" >= 0)`
- **Range**: 0 to 2147483647

# Examples
```julia
Lap_times::Models.ModelType = Models.Model(
    id = IDField(),
    lap = PositiveIntegerField(default=1),
    milliseconds = PositiveIntegerField()
)
```
"""
function PositiveIntegerField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:PositiveIntegerField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate default using validate_default, then enforce the non-negative range
  default = validate_default(default, Union{Int64, Nothing}, "PositiveIntegerField", format2int64)
  if default !== nothing && !(0 <= default <= POSITIVE_INTEGER_MAX)
    throw(_fielderr("The default value for PositiveIntegerField must be between 0 and $(POSITIVE_INTEGER_MAX), got: $default"))
  end

  return sPositiveIntegerField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "INTEGER UNSIGNED",
    format_number_sql, db_default
  )
end

mutable struct sBigIntegerField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Int64, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    BigIntegerField(; kwargs...)

A field for storing 64-bit signed integers, equivalent to PostgreSQL's BIGINT columns.

The `BigIntegerField` stores large whole numbers within the 64-bit signed integer range (-9,223,372,036,854,775,808 to 9,223,372,036,854,775,807). It's ideal for large identifiers, timestamps, population counts, and other numeric data requiring extended range beyond regular integers.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `default::Union{Int64, Nothing} = nothing`: Default value for the field
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = false`: Whether the field should be editable in forms

# Database Mapping
- **PostgreSQL Type**: BIGINT
- **Storage**: 8 bytes per value
- **Range**: -9,223,372,036,854,775,808 to 9,223,372,036,854,775,807
- **Index**: Optional, recommended for frequently queried fields

# Examples

Large identifier field:
```julia
Analytics::Models.ModelType = Models.Model(
    id = IDField(),
    user_id = BigIntegerField(db_index=true),
    session_id = BigIntegerField(),
    timestamp_ms = BigIntegerField()  # Unix timestamp in milliseconds
)
```

Population and statistics:
```julia
Country::Models.ModelType = Models.Model(
    id = IDField(),
    name = CharField(max_length=100),
    population = BigIntegerField(null=true),
    gdp_usd = BigIntegerField(null=true),  # GDP in USD cents
    area_sq_meters = BigIntegerField()
)
```

Large external identifiers:
```julia
SocialMedia::Models.ModelType = Models.Model(
    id = IDField(),
    user = ForeignKey("User"),
    twitter_id = BigIntegerField(unique=true, null=true),
    facebook_id = BigIntegerField(unique=true, null=true),
    follower_count = BigIntegerField(default=0)
)
```

# Common Use Cases
1. **Large Identifiers**: External API IDs, social media IDs
2. **Timestamps**: Unix timestamps in milliseconds or microseconds
3. **Population Data**: Country populations, large counts
4. **Financial Data**: Large monetary values in smallest units
5. **Scientific Data**: Large measurements, particle counts
6. **Analytics**: Large user IDs, session identifiers

# Migration Considerations
- **From IntegerField**: Safe upgrade, no data loss
- **To IntegerField**: Requires validation that all values fit in 32-bit range
- **Index Changes**: Indexes will be recreated with new size
- **Application Code**: May need updates if expecting different ranges
"""
function BigIntegerField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:BigIntegerField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate default using validate_default
  default = validate_default(default, Union{Int64, Nothing}, "BigIntegerField", format2int64)
  

  return sBigIntegerField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "BIGINT",
    format_number_sql, db_default
  )  
end

mutable struct sBooleanField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Bool, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end


"""
    BooleanField(; kwargs...)

A field for storing boolean (true/false) values, equivalent to PostgreSQL's BOOLEAN columns.

The `BooleanField` stores binary true/false values and is ideal for flags, switches, status indicators, and any field that represents a yes/no or on/off state. It maps directly to PostgreSQL's BOOLEAN type and Julia's Bool type.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `unique::Bool = false`: Whether values in this field must be unique (rarely used with booleans)
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `default::Union{Bool, Nothing} = nothing`: Default value for the field (true or false)
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = false`: Whether the field should be editable in forms

# Examples

Basic boolean flags:
```julia
User::Models.ModelType = Models.Model(
    id = IDField(),
    username = CharField(max_length=150),
    is_active = BooleanField(default=true),
    is_staff = BooleanField(default=false),
    email_verified = BooleanField(default=false)
)
```

# Boolean Values and Conversion
A `default` is one of (#1956, Django's `BooleanField.to_python` set):
- **Julia Bool**: `true`, `false`
- **Integers**: `1` (true), `0` (false)
- **Strings**: `"true"`, `"t"` (any case) or exactly `"1"` for true; `"false"`, `"f"` (any case) or exactly
  `"0"` for false. Anything else, `"01"`, `" true"` or `"yes"`, is refused with `FieldValidationError`.
- **NULL**: When `null=true`, accepts `NULL`/`nothing`
A value written or filtered on is a `Bool` or the integer `0`/`1`; text is refused there.
"""
function BooleanField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:BooleanField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate default
  default = validate_default(default, Union{Bool, Nothing}, "BooleanField", normalize_bool_default)
  # Return the field instance
  return sBooleanField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "BOOLEAN",
    format_bool_sql, db_default
  )  
end

mutable struct sDateField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Date, Nothing}
  editable::Bool
  auto_now::Bool
  auto_now_add::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    DateField(; kwargs...)

A field for storing date values (without time), equivalent to PostgreSQL's DATE columns.

The `DateField` stores calendar dates in YYYY-MM-DD format and is ideal for birth dates, event dates, deadlines, and any date information that doesn't require time precision. It maps to PostgreSQL's DATE type and Julia's Date type.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `default::Union{Date, Nothing} = nothing`: Default value for the field. The four accepted input spellings are listed under *Date Input Formats* below; all of them are stored as a `Date`
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = false`: Whether the field should be editable in forms
- `auto_now::Bool = false`: Whether to automatically set to current date on every save
- `auto_now_add::Bool = false`: Whether to automatically set to current date on creation only

# Examples

Basic date fields:
```julia
User::Models.ModelType = Models.Model(
    id = IDField(),
    username = CharField(max_length=150),
    birth_date = DateField(null=true, blank=true),
    join_date = DateField(auto_now_add=true),
    last_login_date = DateField(null=true)
)
```

Event and scheduling:
```julia
Event::Models.ModelType = Models.Model(
    id = IDField(),
    title = CharField(max_length=200),
    event_date = DateField(db_index=true),
    registration_deadline = DateField(),
    created_date = DateField(auto_now_add=true)
)
```

Business dates:
```julia
Invoice::Models.ModelType = Models.Model(
    id = IDField(),
    customer = ForeignKey("Customer"),
    issue_date = DateField(auto_now_add=true),
    due_date = DateField(),
    paid_date = DateField(null=true, blank=true)
)
```

# Auto Date Features

## auto_now_add
Sets the date automatically when the record is first created:
```julia
created_date = DateField(auto_now_add=true)
# Automatically set to today's date on creation
# Never changes after initial creation
```

## auto_now  
Updates the date automatically every time the record is saved:
```julia
last_modified_date = DateField(auto_now=true)
# Set to today's date on every save operation
# Useful for tracking last update dates
```

# Date Input Formats
`default=` accepts all four spellings and stores a `Date` for every one of them (#631 — three of
these raised a raw `MethodError` until the `default=` converter stopped being the SQL formatter):
- **Julia Date**: `Date(2024, 7, 28)`
- **DateTime**: `DateTime(2024, 7, 28, 10, 30)` — the time is dropped
- **ZonedDateTime**: its LOCAL calendar date
- **String**: a date written `yyyy-m-d`, i.e. `"2024-07-28"`, with a year from 1 to 9999. A malformed separator or
  an impossible calendar date (`"2023-02-29"`) raises [`FieldValidationError`](@ref)
"""
function DateField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, auto_now, auto_now_add, db_default) =
    _common_kwargs(Val(:DateField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate default. `normalize_date_default`, NOT the `format_date_sql` formatter passed below:
  # the formatter renders a value into SQL text and returns a String, which is not what this slot
  # holds (#631). The two roles are separate on purpose — see that function's docstring.
  default = validate_default(default, Union{Date, Nothing}, "DateField", normalize_date_default)
  _check_default_year(default, "DateField")
  # Return the field instance
  return sDateField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    auto_now,
    auto_now_add,
    "DATE",
    format_date_sql, db_default
  )  
end

mutable struct sDateTimeField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{ZonedDateTime, DateTime, Nothing}
  editable::Bool
  auto_now::Bool
  auto_now_add::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    DateTimeField(; kwargs...)

A field for storing date and time values with timezone information.

# Keyword Arguments
- `verbose_name::Union{String, Nothing}`: Human-readable name for the field. Default: `nothing`
- `unique::Bool`: If `true`, ensures field values are unique across the table. Default: `false`
- `blank::Bool`: If `true`, allows empty values in forms/validation. Default: `false`
- `null::Bool`: If `true`, allows NULL values in the database. Default: `false`
- `db_index::Bool`: If `true`, creates a database index for faster queries. Default: `false`
- `default::Union{DateTime, Nothing, String}`: Default value for the field. Can be a DateTime object, ISO string, or `nothing`. Default: `nothing`
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool`: If `true`, field can be edited in forms. Default: `false`
- `auto_now::Bool`: If `true`, automatically updates to current datetime on every save. Default: `false`
- `auto_now_add::Bool`: If `true`, automatically sets to current datetime when record is created. Default: `false`
- `type::String`: The database column type. Can be either `"TIMESTAMPTZ"` (default) or `"TIMESTAMP"`. Default: `"TIMESTAMPTZ"`

# Important Note: TIMESTAMPTZ vs TIMESTAMP
By default, `DateTimeField` uses `TIMESTAMPTZ`. 
- **TIMESTAMPTZ** (Recommended): Stores values in UTC internally and converts them to your session's timezone upon retrieval. This ensures consistency across different geographical regions.
- **TIMESTAMP**: Stores the exact date and time provided without any timezone conversion.

# Examples
```julia
# Basic datetime field
created_at = DateTimeField()

# Auto-timestamp fields
created_at = DateTimeField(auto_now_add=true)
updated_at = DateTimeField(auto_now=true)

# Indexed datetime for queries
event_time = DateTimeField(db_index=true, verbose_name="Event Timestamp")

# With default value
scheduled_at = DateTimeField(default=DateTime(2024, 1, 1, 12, 0, 0))

# Optional datetime field
deadline = DateTimeField(null=true, blank=true)```
```
"""
function DateTimeField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, auto_now, auto_now_add, db_default) =
    _common_kwargs(Val(:DateTimeField), kwargs)

  default = get(kwargs, :default, nothing)
  #TIMESTAMPTZ
  type = get(kwargs, :type, "TIMESTAMPTZ") |> uppercase

  # Validate default. A refused string names the write's reason (#1929: not the shape, an offset out of range, a
  # date that does not exist), as the write's `InvalidValueError` does: `validate_default` keeps the converter's
  # `FieldValidationError` text (#1968). #1929 called the converter ahead of it for that, while it still rewrapped
  # every refusal as "Expected type: …, got: String".
  default = validate_default(default, Union{ZonedDateTime, DateTime, Nothing}, "DateTimeField", normalize_datetime_default)
  _check_default_year(default, "DateTimeField")
  # #603: the `!(type isa String)` guard that stood here is gone, because the two lines around it
  # already cover everything it did. `type` is piped through `uppercase` above, which returns a
  # plain `String` for ANY `AbstractString` — so no string spelling could ever reach the guard.
  #
  # It was NOT unreachable for every input, and the distinction is worth recording: `uppercase` has
  # an `AbstractChar` method, so `DateTimeField(type = 'T')` produced `'T'::Char` and the guard DID
  # fire on it. The shape check immediately below absorbs that case unchanged — a `Char` is not
  # `== "TIMESTAMPTZ"` — so the same `FieldValidationError` is still raised, only naming the
  # supported values instead of the type. Anything `uppercase` has no method for (a `Symbol`, an
  # `Int`) raises there, one line earlier, and never reached the guard either.
  if type != "TIMESTAMPTZ" && type != "TIMESTAMP"
    throw(_fielderr("The 'type' must be either 'TIMESTAMPTZ' or 'TIMESTAMP'"))
  end
  # Return the field instance
  return sDateTimeField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    auto_now,
    auto_now_add,
    type,
    format_timezone_sql, db_default
  )  
end

"""
    normalize_date_default(value)

The converter every `DateField` default goes through: a `Date` as it is, a `DateTime` or
`ZonedDateTime` reduced to its calendar date, a string read by the write's own parser (`_date_of_text`,
Django's `parse_date`: `yyyy-m-d`, #1954). Before #1954 a string went through `Date(::AbstractString)`,
which also took `"2024"`, `"2024-01"`, `"-2024-01-01"` and `"02024-01-01"`, texts a write refuses.

Module-level for `normalize_datetime_default`'s reason (#522) — `Migrations._coerce_default`'s
`CDate` arm calls THIS function, so the live side lands on the value a declaration stores. Until
#631 that arm open-coded the same three lines, and its docstring said so.

It exists at all because `DateField` used to hand `validate_default` the field's **formatter**,
`format_date_sql`, which is the right function for a different job: it renders a value into SQL
text, so every one of its arms returns a `String`. The `default` slot is `Union{Date, Nothing}`, and
`validate_default` did not re-check its converter's result — so `DateField(default = "2024-01-01")`,
the spelling `docs/src/fields.md` advertises, put a `String` into a `Date` slot and died with a raw
`MethodError` outside the #231/#239 taxonomy. The two roles have incompatible codomains; the
formatter slot still holds `format_date_sql` (that part was never wrong) and the `default=` converter
is this.

`DateTime`/`ZonedDateTime` drop the time rather than refusing it, which is the contract
`docs/src/fields.md` states and what `format_date_sql` did before. A `ZonedDateTime` yields its
LOCAL calendar date — `Date(::ZonedDateTime)` — matching both the old converter and the `CDate` arm.
"""
function normalize_date_default(value)
  if value === nothing
    nothing
  elseif value isa Date
    value
  elseif value isa Union{DateTime, ZonedDateTime}
    Date(value)
  elseif value isa AbstractString
    d = _date_of_text(String(value))
    d isa Date && return d
    _names_far_date(String(value)) && throw(_fielderr("Invalid default value for DateField. " * _DATE_YEAR_MESSAGE))   # #2035
    throw(_fielderr("Invalid default value for DateField. The date $(repr(String(value))) is invalid: " *
                    (d === :range ? "it is not a calendar date." : "it is not a date in the form yyyy-m-d.")))
  else
    # The type received is named (#1968), as `validate_default`'s generic text did before this converter refused first.
    throw(_fielderr("Invalid default value for DateField. Expected a Date, DateTime, " *
                    "ZonedDateTime, or a parseable date string such as \"2024-07-28\", got $(typeof(value))."))
  end
end

# The message above says why a date string is refused, a wrong shape or a wrong calendar date ("2023-02-29"), so
# the two read differently. A `DateField(default = "nope")` caller sees it as it is (#1968: `validate_default` keeps
# a converter's `PormGError` text), and so does `Migrations._coerce_default`, which invokes this directly:
# `_default_or_drop` logs the message into its warn-and-drop line, where naming the offending date is the whole value.

"""
    normalize_bool_default(value)

The converter every `BooleanField` default goes through, and `Migrations._coerce_default`'s for a
`CBool` column (#1956): a `Bool` as it is, the integer `0` or `1`, or a text `_bool_of_text` reads.
Before #1956 a default went through `parse(Bool, string(x))`, which took `"01"` and `" true"` and refused
`"t"` and `"TRUE"`, and the catalog through `parse(Bool, lowercase(strip(…)))`, which disagreed with it.
"""
function normalize_bool_default(value)::Bool
  value isa Bool && return value
  value isa Integer && value in (0, 1) && return value == 1
  if value isa AbstractString
    b = _bool_of_text(value)
    b === nothing || return b
  end
  throw(_fielderr("Invalid default value for BooleanField: $(value isa AbstractString ? repr(String(value)) : typeof(value)). " *
                  "Use true or false, the integer 0 or 1, or the text \"true\", \"t\", \"1\", \"false\", \"f\" or \"0\"."))
end

"""
    normalize_time_default(value)

The converter every `TimeField` default goes through, and `Migrations._coerce_default`'s for a `CTime`
column, so the catalog side lands on the value a declaration stores (#1954): a `Time` as it is, a
string read by the write's own parser (`_time_of_text`, Django's `parse_time` with up to nine fraction
digits), any other value as `Dates.Time` takes it (`Hour(5)`: the unit is named). Before #1954 a string
went through `Dates.Time(::String)`, which took `"9"` and `"009:30"`, texts a write refuses, and refused
more than three fraction digits, so a microsecond default was refused and a catalog's was dropped.
"""
function normalize_time_default(value)::Time
  value isa Time && return value
  value isa AbstractString || return Time(value)
  t = _time_of_text(String(value))
  t isa Time && return t
  throw(_fielderr("Invalid default value for TimeField. The time $(repr(String(value))) is invalid: " *
                  (t === :range ? "a field is out of range." : "it is not a time in the form " * _TIME_GRAMMAR_TEXT * ".")))
end

"""
    normalize_datetime_default(value)

The converter every `DateTimeField` default goes through: a `DateTime` or `ZonedDateTime` as it is, and a
string read by the write grammar (`parse_timestamp_text`, #1927: Django's `parse_datetime` regex with PormG's
checks), the one `create`, `update` and a filter read a timestamp string with. A text with an offset becomes a
`ZonedDateTime` in that offset's zone (`tz"UTC"` for a zero offset, `FixedTimeZone("Z", 0)` for `Z`,
`FixedTimeZone("UTC±hh:mm", …)` otherwise), a naive text a `DateTime`, and any other text is refused.

Module-level since #522 rather than a closure inside the constructor, because the introspection
readers coerce a live column's default with the SAME converter (`Migrations._coerce_default`) so the
live side lands on the value a declaration stores. One definition, or the two sides drift on exactly
the strings a catalog hands back.
"""
function normalize_datetime_default(value)
  if value === nothing
    nothing
  elseif value isa Union{ZonedDateTime, DateTime}
    value
  elseif value isa AbstractString
    # No TimeZones parse (#1927): the ladder this replaced tried `ZonedDateTime(value, DATETIME_FORMAT)`, then
    # `DateTime(value, DATETIME_FORMAT)`, then `DateTime(value)`, so a default took a different set of spellings from
    # a write of the same field. The parser throws nothing, so an interrupt is never absorbed here (#472).
    # A refusal names the write's reason (#1929, `_timestamp_refusal_message`): the field's constructor raises it as
    # it is, and introspection's warn-and-drop line logs it for a catalog default.
    t = parse_timestamp_text(String(strip(String(value))))
    t.status == _TS_FORMAT && _names_far_timestamp(String(strip(String(value)))) &&
      throw(_fielderr("Invalid default value for DateTimeField. " * _DATETIME_YEAR_MESSAGE))   # #2035
    t.status == _TS_OK || throw(_fielderr("Invalid default value for DateTimeField. " * _timestamp_refusal_message(t.status)))
    t.zone == _TS_NAIVE ? t.local_time : _zoned_of(t)
  else
    throw(_fielderr("Invalid default value for DateTimeField. Expected a DateTime, ZonedDateTime, or parseable " *
                    "datetime string, got $(typeof(value))."))
  end
end

# #2035: a `DateField`'s or a `DateTimeField`'s `default` holds a year a write may store. Asked of a declaration, not in the two
# converters above, which also read the defaults of a live database (`Migrations._coerce_default`).
_check_default_year(::Nothing, ::String) = nothing
function _check_default_year(value::Date, name::String)
  _date_in_range(value) || throw(_fielderr("Invalid default value for $(name). " * _DATE_YEAR_MESSAGE))
  return nothing
end
function _check_default_year(value::Union{DateTime, ZonedDateTime}, name::String)
  _utc_in_range(value) || throw(_fielderr("Invalid default value for $(name). " * _DATETIME_YEAR_MESSAGE))
  return nothing
end

mutable struct sDecimalField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Decimals.Decimal, Nothing}   # #1955: exact, as Django's `DecimalField` holds a `Decimal`
  editable::Bool
  max_digits::Int
  decimal_places::Int
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    DecimalField(; kwargs...)

A field for storing decimal numbers with fixed precision and scale.

# Keyword Arguments
- `verbose_name::Union{String, Nothing}`: Human-readable name for the field. Default: `nothing`
- `unique::Bool`: If `true`, ensures field values are unique across the table. Default: `false`
- `blank::Bool`: If `true`, allows empty values in forms/validation. Default: `false`
- `null::Bool`: If `true`, allows NULL values in the database. Default: `false`
- `db_index::Bool`: If `true`, creates a database index for faster queries. Default: `false`
- `default`: Default value for the field, held as an exact `Decimals.Decimal` (#1955): a number's text
  (`"12345678901234567890.123"`, `"1.5e3"`, on the grammar a write takes), a `Decimal`, an integer, or a
  float (taken as the decimal its shortest text spells: `0.1` is `0.1`). The DDL renders every digit.
  Default: `nothing`
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool`: If `true`, field can be edited in forms. Default: `false`
- `max_digits::Int`: Maximum number of digits allowed (including decimal places). Default: `10`.
  **At most `15` on SQLite**, which has no exact decimal type: its NUMERIC affinity keeps only 15
  significant digits, so `makemigrations` raises `BackendCapabilityError` for a wider declaration
  rather than create a column that would round values as they are written (#648). PostgreSQL
  accepts any width.
- `decimal_places::Int`: Number of decimal places to store. Default: `2`

# Examples
```julia
# Currency field (2 decimal places)
price = DecimalField(max_digits=10, decimal_places=2)

# High precision scientific values
measurement = DecimalField(max_digits=15, decimal_places=6)

# Percentage with 4 decimal places; the default is the exact `Decimal` 0.1250
rate = DecimalField(max_digits=7, decimal_places=4, default="0.1250")

# Financial calculation field
amount = DecimalField(
    max_digits=12, 
    decimal_places=2, 
    verbose_name="Transaction Amount",
    db_index=true
)

# Optional decimal field
discount = DecimalField(
    max_digits=5, 
    decimal_places=2, 
    null=true, 
    blank=true
)
```
"""
function DecimalField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, primary_key, db_default) =
    _common_kwargs(Val(:DecimalField), kwargs)

  default = get(kwargs, :default, nothing)
  max_digits = get(kwargs, :max_digits, 10)
  decimal_places = get(kwargs, :decimal_places, 2)

  # Validate primary_key rejection for Decimal (Best practice)
  if primary_key === true
    throw(_fielderr("DecimalField cannot be used as a Primary Key due to precision comparison risks. Use IDField or CharField instead."))
  end

  
  # Validate default using validate_default
  # A `Decimal` goes through the converter as well (#1955): `validate_default` keeps a value of the slot's type as
  # given, so a `Decimal` past a write's range, or a negative zero, would be stored unchecked.
  default isa Decimals.Decimal && (default = format2decimal(default))
  default = validate_default(default, Union{Decimals.Decimal, Nothing}, "DecimalField", format2decimal)
  # #646: width keywords, not defaults — `validate_default` paired `Int` with an `Int64` converter.
  max_digits = _int_kwarg("DecimalField", "max_digits", max_digits; strings = true)
  decimal_places = _int_kwarg("DecimalField", "decimal_places", decimal_places; strings = true)
  
  # Validate scale vs precision
  if decimal_places > max_digits
    throw(_fielderr("DecimalField 'decimal_places' ($decimal_places) cannot be greater than 'max_digits' ($max_digits)"))
  end
  # #1967: a default the column cannot hold is refused here, on every engine, rather than rounded by the engine when a
  # row takes it (and, on MySQL, in its catalog, so the plan never converged).
  if default isa Decimals.Decimal
    reason = _decimal_default_bounds(default, max_digits, decimal_places)
    reason === nothing || throw(_fielderr("Invalid default value for DecimalField: " * reason))
  end

  return sDecimalField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    max_digits,
    decimal_places,
    "DECIMAL",
    format_number_sql, db_default
  )
end

mutable struct sEmailField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    EmailField(; kwargs...)

A field for storing and validating email addresses.

# Keyword Arguments
- `verbose_name::Union{String, Nothing}`: Human-readable name for the field. Default: `nothing`
- `unique::Bool`: If `true`, ensures field values are unique across the table. Default: `false`
- `blank::Bool`: If `true`, allows empty values in forms/validation. Default: `false`
- `null::Bool`: If `true`, allows NULL values in the database. Default: `false`
- `db_index::Bool`: If `true`, creates a database index for faster queries. Default: `false`
- `default::Union{String, Nothing}`: Default email address. Default: `nothing`
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool`: If `true`, field can be edited in forms. Default: `false`

# Examples
```julia
# Basic email field
email = EmailField()

# Unique email for user accounts
user_email = EmailField(unique=true, verbose_name="User Email")

# Optional contact email
contact_email = EmailField(null=true, blank=true)

# Email with default value
notification_email = EmailField(default="admin@example.com")

# Indexed email for fast lookups
primary_email = EmailField(
    unique=true, 
    db_index=true, 
)
```
"""
function EmailField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:EmailField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate default
  default = _default_string("EmailField", default)   # #612
  # Return the field instance
  return sEmailField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "VARCHAR",
    format_text_sql, db_default
  )  
end

# ============================================================================
# Password Field 
# ============================================================================

# Password Field Definition

mutable struct sPasswordField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  max_length::Int  # Length of stored hash (Django uses VARCHAR(128))
  auto_hash::Bool  # Accepted for Django compat; PormG performs no hashing
  db_default::DbDefault
end

"""
    PasswordField(; kwargs...)

A `VARCHAR(128)` field for storing a Django-format password hash.

`PasswordField` is a storage type only: PormG does not hash or verify passwords. Produce the
hash in your application and assign the resulting string to this field. The stored format
matches Django's authentication system, so tables written this way stay compatible with
Django's own auth code.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values  
- `editable::Bool = true`: Whether the field should be editable in forms
- `max_length::Int = 128`: Maximum length for stored hash (Django default)
- `auto_hash::Bool = true`: Accepted for Django compatibility; PormG performs no hashing

# Database Mapping
- **PostgreSQL Type**: VARCHAR(128)
- **Storage Format**: `pbkdf2_sha256\$iterations\$salt\$base64hash`
- **Index**: Not indexed by default (passwords shouldn't be queried)

# Stored Format
The password is stored in Django-compatible format:
```
pbkdf2_sha256\$720000\$salt\$base64encodedHash
```

Where:
- `pbkdf2_sha256`: Algorithm identifier
- `720000`: Number of iterations
- `salt`: Random 22-character salt
- `base64encodedHash`: The derived key in base64

# Examples

Basic password field:
```julia
# Define a User model with password
User::Models.ModelType = Models.Model(
    id = Models.IDField(),
    username = Models.CharField(max_length=150, unique=true),
    email = Models.EmailField(unique=true),
    password = Models.PasswordField()
)
```

Hashing and verification live in your application, not in PormG — generate the Django-format
hash there and assign the resulting string to the field.

# Migration from Django
If you're migrating from a Django application, password hashes are fully compatible.
Users can continue to log in without any password reset.

# See Also
- `CharField` for generic string storage
- Django's password management documentation
"""
function PasswordField(; kwargs...)
  (; verbose_name, blank, null, db_column, editable, auto_hash, db_default) =
    _common_kwargs(Val(:PasswordField), kwargs)

  max_length = get(kwargs, :max_length, 128)

  max_length = _int_kwarg("PasswordField", "max_length", max_length)   # #614
  max_length < 64 && throw(_fielderr("The 'max_length' must be at least 64 to store password hashes"))
  
  # Return the field instance
  return sPasswordField(
    verbose_name,
    false, # primary_key - passwords should never be primary keys
    false, # unique - passwords should not be unique (allows same password for different users)
    blank,
    null,
    false, # db_index - never index passwords
    db_column,
    nothing, # default - no default password
    editable,
    "VARCHAR",
    format_text_sql,
    max_length,
    auto_hash, db_default
  )
end

mutable struct sFloatField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Float64, String, Int64, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    FloatField(; kwargs...)

A field for storing floating-point numbers with double precision.

# Keyword Arguments
- `verbose_name::Union{String, Nothing}`: Human-readable name for the field. Default: `nothing`
- `unique::Bool`: If `true`, ensures field values are unique across the table. Default: `false`
- `blank::Bool`: If `true`, allows empty values in forms/validation. Default: `false`
- `null::Bool`: If `true`, allows NULL values in the database. Default: `false`
- `db_index::Bool`: If `true`, creates a database index for faster queries. Default: `false`
- `default::Union{Float64, String, Int64, Nothing}`: Default value for the field. Default: `nothing`
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool`: If `true`, field can be edited in forms. Default: `false`

# Examples
```julia
# Basic float field
temperature = FloatField()

# Scientific measurement with default
ph_level = FloatField(default=7.0)

# Optional measurement
weight = FloatField(null=true)
```
"""
function FloatField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, primary_key, db_default) =
    _common_kwargs(Val(:FloatField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate primary_key rejection for Float (Best practice)
  if primary_key === true
    throw(_fielderr("FloatField cannot be used as a Primary Key due to precision comparison risks. Use IDField or CharField instead."))
  end

  
  # Validate default using validate_default
  default = validate_default(default, Union{Float64, Nothing}, "FloatField", format2float64)
  

  return sFloatField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "FLOAT",
    format_number_sql, db_default
  )  
end

mutable struct sImageField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    ImageField(; kwargs...)

A field for storing image file references and metadata.

# Keyword Arguments
- `verbose_name::Union{String, Nothing}`: Human-readable name for the field. Default: `nothing`
- `unique::Bool`: If `true`, ensures field values are unique across the table. Default: `false`
- `blank::Bool`: If `true`, allows empty values in forms/validation. Default: `false`
- `null::Bool`: If `true`, allows NULL values in the database. Default: `false`
- `db_index::Bool`: If `true`, creates a database index for faster queries. Default: `false`
- `default::Union{String, Nothing}`: Default image path or URL. Default: `nothing`
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool`: If `true`, field can be edited in forms. Default: `false`

# Examples
```julia
# Basic image field
avatar = ImageField()

# Product image with default
product_image = ImageField(
    default="/static/images/default-product.jpg",
    verbose_name="Product Image"
)

# Optional profile picture
profile_pic = ImageField(null=true)

# Unique banner image
banner = ImageField(
    unique=true,
    db_index=true
)
```
"""
function ImageField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:ImageField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate default
  default = _default_string("ImageField", default)   # #612
  # Return the field instance
  return sImageField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "BLOB",
    format_text_sql, db_default
  )  
end

"""
    FileField(; kwargs...)

Django-compatibility alias for storing file upload paths. Behaves identically to `ImageField`.
Accepted kwargs: `verbose_name`, `unique`, `blank`, `null`, `db_index`, `default`, `editable`, `upload_to`, `max_length`.
"""
function FileField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:FileField), kwargs)

  default = get(kwargs, :default, nothing)
  default = _default_string("FileField", default)    # #612

  return sImageField(
    verbose_name,
    false,
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "BLOB",
    format_text_sql, db_default
  )
end

mutable struct sTextField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    TextField(; kwargs...)

A field for storing large amounts of text without length restrictions.

# Keyword Arguments
- `verbose_name::Union{String, Nothing}`: Human-readable name for the field. Default: `nothing`
- `unique::Bool`: If `true`, ensures field values are unique across the table. Default: `false`
- `blank::Bool`: If `true`, allows empty values in forms/validation. Default: `false`
- `null::Bool`: If `true`, allows NULL values in the database. Default: `false`
- `db_index::Bool`: If `true`, creates a database index for faster queries. Default: `false`
- `default::Union{String, Nothing}`: Default text content. Default: `nothing`
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool`: If `true`, field can be edited in forms. Default: `false`

# Examples  
```julia
# Basic text field for long content
description = TextField()

# Blog post content
content = TextField(blank=true)

# Optional notes field
notes = TextField(null=true, blank=true)

# Indexed text field for search
searchable_content = TextField(
    db_index=true
)

# Text field with default content
template = TextField(
    default="Enter your text here...",
    verbose_name="Template Content"
)
```
"""
function TextField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:TextField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate default
  default = _default_string("TextField", default)    # #612
  # Return the field instance
  return sTextField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "TEXT",
    format_text_sql, db_default
  )  
end

mutable struct sTimeField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Time, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    TimeField(; kwargs...)

Time of day with no date component — SQL `TIME`.

`default` accepts a `Time`, an ISO time string (e.g. `"09:30:00"`), a `DateTime` (its time of day)
or a time period such as `Hour(5)`; an invalid value raises `FieldValidationError` at model-definition
time rather than on the first insert. A `Bool` or a bare number is refused (#885): `Time(5)` reads it
as an hour, so `default = 5` was 05:00 and `default = true` was 01:00.

A value written to the column, or compared with it in a filter (`filter`, `Q`, `@in`, `@range`, a relation
path, an aggregate alias), is a `Time` or a time-of-day string, bound as the text `string(::Time)` gives
(`"9:30"` and `Time(9, 30)` are both `"09:30:00"`); anything else raises `InvalidValueError` before any
SQL (#1904, `Models.format_time_sql`). So is a value compared with `F("time")`, on either side (#1908).

PostgreSQL and MySQL keep microseconds, so there a time that is not a whole number of them raises
`InvalidValueError` too; SQLite keeps the nanoseconds (#2005). `trunc(t, Microsecond)` cuts one.

# Examples
```julia
Team_store::Models.ModelType = Models.Model("team_store",
  id           = Models.IDField(),
  name         = Models.CharField(max_length = 100),
  opening_time = Models.TimeField(),
  closing_time = Models.TimeField(null = true),
)
```

See also [`DateField`](@ref), [`DateTimeField`](@ref), [`DurationField`](@ref).
"""
function TimeField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:TimeField), kwargs)

  default = get(kwargs, :default, nothing)

  # #885: `Time(x)` takes any real number as the HOUR (`Bool <: Integer <: Real`), so
  # `default = true` was 01:00 and `default = 5` or `5.0` was 05:00 — silently, and `5` could as
  # well mean seconds or minutes.
  # Refused before `validate_default`, whose `catch` replaced this message with its generic "Expected type" one until
  # #1968 (the #612 / BinaryField pattern), and still would for `Time(5)`'s own error. `Hour(5)` stays: the unit is named.
  if default isa Real
    throw(_fielderr("TimeField: 'default' must be a Dates.Time or an ISO time string such as \"00:01:30\", got $(typeof(default)) ($(default)). A number has no unit here — `Time(5)` reads 5 as the hour, 05:00; spell the time you mean, e.g. `Time(0, 0, 5)` or `Hour(5)`."))
  end
  default = validate_default(default, Union{Time, Nothing}, "TimeField", normalize_time_default)
  # Return the field instance
  return sTimeField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "TIME",
    format_time_sql, db_default   # #1904: its own formatter, so a filter value is checked and spelled as a write
  )  
end

mutable struct sBinaryField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{Vector{UInt8}, Nothing}
  editable::Bool
  type::String
  formatter::Function
  max_length::Union{Int, Nothing}
  db_default::DbDefault
end

# #751: the largest `max_length` a `BinaryField` accepts — 1 GiB, PostgreSQL's limit for one `bytea`
# value (SQLite's default `SQLITE_MAX_LENGTH` is lower still). A larger bound constrains nothing, and
# on PostgreSQL one above 2147483647 is a `bigint` literal that `pg_get_constraintdef` deparses as
# `<= '3000000000'::bigint`, which the reader does not match — so `makemigrations` re-added the same
# CHECK on every run. Refusing the declaration makes that shape unrepresentable on both engines, and
# the readers leave a live bound above it unread (`Migrations._reader_checks`) for the same reason.
const BINARY_FIELD_MAX_BYTES = 1_073_741_824

"""
    BinaryField(; max_length = nothing, kwargs...)

A column for raw binary payloads — images, compressed blobs, encrypted content.

**Database Type**: `BYTEA` on PostgreSQL, `BLOB` on SQLite.

Values are **raw bytes in and raw bytes out**: write a `Vector{UInt8}` and read a `Vector{UInt8}`
back. Arbitrary byte sequences round-trip intact, including `0x00` and payloads that are not valid
UTF-8.

An `AbstractString` is also accepted on write and stored as its **UTF-8 code units** — the form
that keeps a column which used to be `TEXT` writable without an app edit. To store the *decoded*
bytes of an encoded string, decode it yourself: `hex2bytes(s)`, `base64decode(s)`.

# Keyword Arguments
- `max_length::Union{Int, Nothing} = nothing`: maximum payload size in **bytes** (not characters).
  Enforced both before the query is built and by a `CHECK` constraint in the DDL —
  `octet_length` on PostgreSQL, `length` on SQLite. `nothing` means unbounded. At most
  `1073741824` (1 GiB, PostgreSQL's limit for one `bytea` value); a larger bound raises
  `FieldValidationError`, because it would constrain nothing.
- `default::Union{Vector{UInt8}, Nothing} = nothing`: rendered into the DDL as a byte literal
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
  (`'\\x…'::bytea` / `X'…'`). Must be a `Vector{UInt8}`; a `String` raises
  `FieldValidationError` rather than guessing whether you meant its code units or a decoded
  encoding. Keep it small — it is written verbatim into generated model files.
- Plus the common field kwargs: `verbose_name`, `unique`, `blank`, `null`, `db_index`,
  `db_column`, `editable`.

# Examples
```julia
Technical_document::Models.ModelType = Models.Model("technical_document",
  id        = Models.IDField(),
  name      = Models.CharField(max_length = 200),
  file_data = Models.BinaryField(max_length = 5_000_000),   # BYTEA / BLOB, ≤ 5 MB
  mime_type = Models.CharField(max_length = 100),
)

Technical_document.objects.create(
  "name"      => "2024 Monza aero package",
  "file_data" => read("aero.pdf"),      # Vector{UInt8}
  "mime_type" => "application/pdf",
)
```

!!! note "SQLite reads a blob written by another Julia process"
    SQLite.jl stores unrecognized Julia values by serializing them into a BLOB, and its reader
    deserializes any blob carrying that serialization header. A payload PormG wrote is returned
    verbatim; one written by a different Julia program via `sqlserialize` may come back as the
    original object instead of bytes. Inherent to the driver, not to PormG.

See also [`FileField`](@ref), [`TextField`](@ref), [`CharField`](@ref).
"""
function BinaryField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:BinaryField), kwargs)

  default = get(kwargs, :default, nothing)
  max_length = get(kwargs, :max_length, nothing)

  # Validate default (#296). The reject case is checked HERE rather than left to
  # `validate_default`, whose `catch` discarded the converter's exception for a generic "Expected type: …" message
  # until #1968 (it keeps a `PormGError`'s text now) — the same reason UUIDField and JSONField pre-check their
  # string defaults. `validate_default` still runs, to normalize the other byte-vector spellings
  # (`codeunits`, reinterpreted buffers, views) into a plain `Vector{UInt8}`.
  #
  # A String is rejected on purpose, even though the WRITE path accepts one as UTF-8 code units:
  # here the caller is defining a model, and `default = "0102"` is far more likely to mean the two
  # bytes `0x01 0x02` than the four characters. Guessing either way silently writes the wrong
  # DEFAULT into the schema, so name the two decodings instead.
  if !(default isa Union{Nothing, AbstractVector{UInt8}})
    throw(_fielderr(_binary_default_message(default)))
  end
  default = validate_default(default, Union{Vector{UInt8}, Nothing}, "BinaryField", _binary_default_bytes)
  # A String with no digit in it means "no limit". One WITH a digit is parsed by `_int_kwarg` below
  # (#646 — it went through `validate_default(…, Int, …, format2int64)`, wrong on a 32-bit build).
  max_length isa AbstractString && !occursin(r"\d", max_length) && (max_length = nothing)
  # #614: `nothing` is still the no-limit spelling; anything else goes through the shared integer
  # keyword policy. This was an `isa Int` check, so `BinaryField(max_length = Int32(50))` was
  # refused as "not an integer or nothing" — about a value that is plainly an integer.
  max_length === nothing || (max_length = _int_kwarg("BinaryField", "max_length", max_length; strings = true))
  if max_length isa Int && max_length <= 0
    throw(_fielderr("The 'max_length' must be a positive integer"))
  end
  if max_length isa Int && max_length > BINARY_FIELD_MAX_BYTES
    throw(_fielderr("The 'max_length' of a BinaryField cannot exceed $(BINARY_FIELD_MAX_BYTES) bytes " *
                    "(1 GiB, PostgreSQL's limit for one bytea value), got $(max_length); a larger bound " *
                    "constrains nothing. Use max_length = nothing for no limit"))
  end
  # Return the field instance
  return sBinaryField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    # The canonical (SQLite) spelling. Each backend's reverse type map translates it —
    # `sqlite_type_map_reverse["BLOB"] == "BLOB"`, `postgres_type_map_reverse["BLOB"] == "bytea"` —
    # the same way "TIMESTAMPTZ" becomes DATETIME on SQLite. Keeping one canonical string is what
    # lets the migration planner diff two BinaryFields without knowing the backend.
    "BLOB",
    format_binary_sql,
    max_length, db_default
  )
end

mutable struct sDurationField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    DurationField(; kwargs...)

An elapsed time span — `INTERVAL` on both PostgreSQL and SQLite.

`default` is validated at model-definition time and re-raised as `FieldValidationError`, so a bad
`default=` surfaces where the mistake is rather than on the insert path (where the same coercion
raises `InvalidValueError`).

# Examples
```julia
Pit_task::Models.ModelType = Models.Model("pit_task",
  id                 = Models.IDField(),
  name               = Models.CharField(max_length = 200),
  estimated_duration = Models.DurationField(),
  actual_duration    = Models.DurationField(null = true),
)
```

See also [`TimeField`](@ref), [`DateTimeField`](@ref).
"""
function DurationField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:DurationField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate default. `format_duration_sql` raises InvalidValueError — correct on the insert/update
  # path, but here the caller's mistake is the `default=` kwarg at model-definition time. Re-raise as
  # FieldValidationError so every field constructor reports the same category (#239), matching the
  # UUIDField/JSONField string-default paths and validate_default's converter branch.
  default = if default === nothing
    nothing
  else
    try
      format_duration_sql(default)
    catch e
      e isa InvalidValueError || rethrow(e)
      throw(FieldValidationError("Invalid default value for DurationField: $(e.msg)"))
    end
  end
  # Return the field instance
  return sDurationField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "INTERVAL",
    format_duration_sql, db_default
  )
end

# ============================================================================
# UUID Field
# ============================================================================

mutable struct sUUIDField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  auto_add::Bool
  db_default::DbDefault
end

"""
    UUIDField(; kwargs...)

A field for storing universally unique identifiers (UUIDs).

Maps to PostgreSQL's native `UUID` type and stores as `TEXT` in SQLite.
Values are validated against the standard UUID format (8-4-4-4-12 hex digits).

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `primary_key::Bool = false`: Whether this field is the primary key for the table
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `default::Union{String, Nothing} = nothing`: Default UUID value as a string
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = true`: Whether the field should be editable in forms
- `auto_add::Bool = false`: If true, automatically generates a UUID (`uuid4()`) when creating a new record without a provided value.

# Database Mapping
- **PostgreSQL Type**: UUID
- **SQLite Type**: TEXT

# Examples
```julia
using UUIDs

Session::Models.ModelType = Models.Model(
    id = IDField(),
    session_token = UUIDField(unique=true, db_index=true),
    user_id = ForeignKey("User")
)
```
"""
function UUIDField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, primary_key, auto_add, db_default) =
    _common_kwargs(Val(:UUIDField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate UUID format for string defaults (validate_default won't invoke the
  # converter when the value already matches Union{String, Nothing})
  if default isa AbstractString
    # `format_uuid_sql` raises InvalidValueError — correct on the insert/update path, but here the
    # caller's mistake is the `default=` kwarg at model-definition time. Re-raise as
    # FieldValidationError so every field constructor reports the same category (#239);
    # validate_default (the `else` branch) already does this for non-String defaults.
    default = try
      format_uuid_sql(default)
    catch e
      e isa InvalidValueError || rethrow(e)
      throw(FieldValidationError("Invalid default value for UUIDField: $(e.msg)"))
    end
  else
    default = validate_default(default, Union{String, Nothing}, "UUIDField", x -> format_uuid_sql(x))
  end

  return sUUIDField(
    verbose_name,
    primary_key,
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "UUID",
    format_uuid_sql,
    auto_add, db_default
  )
end

# ============================================================================
# Network address fields (#28)
# ============================================================================

# A `default=` for either network field: normalized by the field's own formatter, so the declared
# default is stored in the same text a written value is, and re-raised as FieldValidationError — the
# UUIDField pattern (#239). Called directly rather than through `validate_default`, whose `catch` replaced the
# formatter's message with "Expected type: …" until #1968.
function _network_default(field_type::AbstractString, value, formatter::Function, protocol::AbstractString = "both")
  value === nothing && return nothing
  value isa Union{AbstractString, Sockets.IPAddr} ||
    throw(_fielderr("$(field_type): 'default' must be a String, a Sockets.IPv4 / Sockets.IPv6 address or nothing, got $(typeof(value))."))
  try
    return check_ip_protocol(protocol, formatter(value))
  catch e
    e isa InvalidValueError || rethrow(e)
    throw(FieldValidationError("Invalid default value for $(field_type): $(e.msg)"))
  end
end

# Django spells the choices `"both"`, `"IPv4"` and `"IPv6"` and compares them case-insensitively;
# the slot holds the lower-cased form so a model file says one thing however it was declared.
function _ip_protocol_kwarg(value)::String
  value isa AbstractString ||
    throw(_fielderr("GenericIPAddressField: 'protocol' must be a String (\"both\", \"IPv4\" or \"IPv6\"), got $(typeof(value))."))
  p = lowercase(strip(String(value)))
  p in ("both", "ipv4", "ipv6") ||
    throw(_fielderr("GenericIPAddressField: 'protocol' must be \"both\", \"IPv4\" or \"IPv6\", got $(repr(String(value)))."))
  return p
end

mutable struct sGenericIPAddressField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  protocol::String
  unpack_ipv4::Bool
  db_default::DbDefault
end

"""
    GenericIPAddressField(; kwargs...)

One IPv4 or IPv6 host address — PostgreSQL's native `inet`. Django's field of the same name, so a
Django project imports into it unchanged.

Values are read and written as a `String`; a `Sockets.IPv4` or `Sockets.IPv6` is accepted on write.
PormG validates a value before it is sent and writes it in the text PostgreSQL prints for it — IPv6
compressed and lower-cased, `0:0:0:0:0:ffff:a00:1` as `::ffff:10.0.0.1` — which is also the form a
`default=` must take to match the catalog.

**PostgreSQL only.** SQLite has no type that stores an address with `inet`'s semantics, and PormG
does not emulate one: creating or altering a SQLite table with this field raises
`BackendCapabilityError`.

A value with a `/prefix` is refused with `InvalidValueError`: this field holds a host, and a network
belongs in a [`CIDRField`](@ref). An empty string is refused too; store `nothing` in a
`null = true` field instead.

# Keyword Arguments
- `protocol::String = "both"`: `"both"`, `"IPv4"` or `"IPv6"` (any case). A write of the other family raises `InvalidValueError`
- `unpack_ipv4::Bool = false`: store an IPv4-mapped address (`::ffff:10.0.0.1`) as its IPv4 form (`10.0.0.1`). Only with `protocol = "both"`
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `default::Union{String, Nothing} = nothing`: Default address, normalized like a written value
- `db_default::Union{NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). Pin it to PostgreSQL — `(postgres = "inet_client_addr()",)`. A fixed address is a literal, not an expression: declare it as `default`, since a literal `db_default` (`'10.0.0.1'::inet`) is refused (#1033). The portable spellings (`"CURRENT_TIMESTAMP"`, …) are not addresses. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = true`: Whether the field should be editable in forms

# Database Mapping
- **PostgreSQL Type**: inet
- **SQLite**: none — rendering the column raises `BackendCapabilityError` (see above)

# Examples
```julia
Pit_wall_session::Models.ModelType = Models.Model("pit_wall_session",
  id          = Models.IDField(),
  team        = Models.CharField(max_length = 100),
  client_ip   = Models.GenericIPAddressField(),
  relay_ip    = Models.GenericIPAddressField(protocol = "IPv4", null = true),
  garage_lan  = Models.CIDRField(),
)
```

See also [`CIDRField`](@ref).
"""
function GenericIPAddressField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, unpack_ipv4, db_default) =
    _common_kwargs(Val(:GenericIPAddressField), kwargs)

  protocol = _ip_protocol_kwarg(get(kwargs, :protocol, "both"))
  # Django's own rule and wording: unpacking turns an IPv6 value into an IPv4 one, so it only means
  # something on a field that accepts both.
  unpack_ipv4 && protocol != "both" &&
    throw(_fielderr("GenericIPAddressField: you can only use `unpack_ipv4` if `protocol` is set to \"both\", got protocol = \"$protocol\"."))

  formatter = unpack_ipv4 ? format_inet_unpacked_sql : format_inet_sql
  default = _network_default("GenericIPAddressField", get(kwargs, :default, nothing), formatter, protocol)

  return sGenericIPAddressField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "INET",
    formatter,
    protocol, unpack_ipv4, db_default
  )
end

mutable struct sCIDRField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    CIDRField(; kwargs...)

One IPv4 or IPv6 network in CIDR notation — PostgreSQL's native `cidr`.

Values are read and written as a `String`; a `Sockets.IPv4` or `Sockets.IPv6` is accepted on write
as a one-address network. A value is written in the text PostgreSQL prints for it, always with its
prefix: a value without one is the full-width network (`10.0.0.1` is stored as `10.0.0.1/32`).

**PostgreSQL only**, as [`GenericIPAddressField`](@ref) is: on SQLite, rendering the column raises
`BackendCapabilityError`.

A value with bits set to the right of its mask raises `InvalidValueError`, as PostgreSQL refuses
it: `10.0.0.1/24` is a host inside `10.0.0.0/24`, and the message names that network.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `default::Union{String, Nothing} = nothing`: Default network, normalized like a written value
- `db_default::Union{NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). Pin it to PostgreSQL. A fixed network is a literal, not an expression: declare it as `default`, since a literal `db_default` (`'10.0.0.0/8'::cidr`) is refused (#1033). The portable spellings (`"CURRENT_TIMESTAMP"`, …) are not addresses. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = true`: Whether the field should be editable in forms

# Database Mapping
- **PostgreSQL Type**: cidr
- **SQLite**: none — rendering the column raises `BackendCapabilityError` (see above)

# Examples
```julia
Team_network::Models.ModelType = Models.Model("team_network",
  id       = Models.IDField(),
  team     = Models.CharField(max_length = 100),
  subnet   = Models.CIDRField(unique = true),
)
```

See also [`GenericIPAddressField`](@ref).
"""
function CIDRField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:CIDRField), kwargs)

  default = _network_default("CIDRField", get(kwargs, :default, nothing), format_cidr_sql)

  return sCIDRField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "CIDR",
    format_cidr_sql, db_default
  )
end

# ============================================================================
# Search Vector Field (#1021)
# ============================================================================

mutable struct sSearchVectorField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  # #1032: a generated column, `GENERATED ALWAYS AS (…) STORED`. BEFORE `db_default`, which stays the
  # last slot by the rule above: `config` is a `Union{Nothing, String}` too, so beside `db_default` a
  # swapped positional argument would type-check. Not named `generated`: that slot name means
  # IDENTITY to `field_to_column` and the column compiler. `nothing` in all three is the column
  # `update` fills.
  generated_from::Union{Nothing, Tuple{Vararg{String}}}
  config::Union{Nothing, String}
  weights::Union{Nothing, Tuple{Vararg{String}}}
  db_default::DbDefault
end

"""
    SearchVectorField(; kwargs...)

A stored full-text document — PostgreSQL's native `tsvector`, Django's `SearchVectorField`. It holds
what `SearchVector(…)` computes, so a search reads the stored document instead of parsing the text
of every row on every query.

Fill it from text columns with `update` and a `SearchVector`, and search it with the `@search`
lookup, which on this column renders `col @@ query` with no `to_tsvector`:

```julia
M.Race.objects.filter("year" => 2009).update("search_vector" => SearchVector("name"; config = "english"))
M.Race.objects.filter("search_vector__@search" => SearchQuery("grand prix"; config = "english"))
M.Race.objects.values("name", "rank" => SearchRank("search_vector", SearchQuery("monaco"; config = "english")))
```

Filled that way, the column does not refresh itself: re-run the `update` after the text changes.
Declare it with `generated_from` instead and PostgreSQL keeps it current, as a generated column
(`GENERATED ALWAYS AS (…) STORED`) computed from the named columns on every insert and update:

```julia
search_vector = Models.SearchVectorField(generated_from = ("title", "body"), config = "simple",
                                         weights = ("A", "B"))
```

A query's config must be the one the document was built with, or a stemmed word will not match. A GIN
index on the column (`Models.Index(fields = ("search_vector",), method = "gin", name = …)`) serves
`@search`.

It reads as the `tsvector`'s text, a `String` (`'grand':2 'monaco':1 'prix':3`), and a `String` it is
given is that text, parsed by PostgreSQL as a `tsvector` literal. A pattern lookup (`@contains`, …)
on it raises `FilterError`: search it with `@search`. `SearchVector`, `SearchHeadline` and the
`to_tsvector` the lookup puts around a text column do not take it, since it is already a document.

**PostgreSQL only**: on SQLite, rendering the column raises `BackendCapabilityError`. A generated
one is created by schema management (PostgreSQL 12 or newer), and PormG writes nothing to it:
naming it in `create`, `update`, `save` or a bulk write raises `InvalidValueError`, and leaving it out
lets PostgreSQL compute it. Turning a generated column back into a plain one (removing
`generated_from`, PostgreSQL 13 or newer) keeps its data. Turning a plain column into a generated one, or changing what it
is generated from, drops and re-creates the column and its indexes, which `migrate` runs only with
`destructive = true`.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values. Usually `true`: a new row
  has no document until the `update` fills it
- `db_index::Bool = false`: A plain b-tree index, which no full-text search uses. Declare a GIN
  `Models.Index` instead
- `default`: not accepted — raises `FieldValidationError`. A document literal is stored in the form
  PostgreSQL rewrites it to, so a declared one would never compare equal to the column. Every row's
  document comes from its own text, through `update`: declare the column `null = true` and fill it
- `db_default::Union{NamedTuple, Nothing} = nothing`: accepted as on every field (#496), but not a way
  to give the column a document. A literal one (`''::tsvector`) raises `FieldValidationError`: it
  reads back from the catalog as a value rather than the expression declared, so `makemigrations`
  would plan it again each time (#1033)
- `editable::Bool = false`: Whether the field should be editable in forms
- `generated_from::Union{Tuple, Vector, Nothing} = nothing`: the database column names (a field's
  `db_column` where it sets one) a generated column is computed from, in order. Each is cast to text
  and `COALESCE`d, so a NULL one adds nothing. They must be other columns of the same model, and not
  generated ones (`ModelDefinitionError`, when the model is defined)
- `config::Union{String, Nothing} = nothing`: the text-search config of a generated column, such as
  `"english"`. Required with `generated_from`: PostgreSQL computes a generated column only from an
  expression that does not depend on a server setting
- `weights::Union{Tuple, Vector, Nothing} = nothing`: one label from `"A"` to `"D"` per column of
  `generated_from`, as `SearchVector`'s `weight`. Without it, the columns form one unweighted document

A `generated_from` that is empty, names a column twice or names something that is not an identifier,
a missing or invalid `config`, `weights` of another length or with another label, `config` or
`weights` without `generated_from`, and a `db_default` beside it raise `FieldValidationError`.

# Database Mapping
- **PostgreSQL Type**: tsvector
- **SQLite**: none — rendering the column raises `BackendCapabilityError` (see above)

# Examples
```julia
Race::Models.ModelType = Models.Model("race",
  raceid = Models.IDField(),
  name   = Models.CharField(max_length = 255),
  search_vector = Models.SearchVectorField(null = true),
  indexes = [Models.Index(fields = ("search_vector",), method = "gin", name = "race_search_vector_gin")],
)

# Generated: PostgreSQL computes the document from `name` on every write.
Race::Models.ModelType = Models.Model("race",
  raceid = Models.IDField(),
  name   = Models.CharField(max_length = 255),
  search_vector = Models.SearchVectorField(generated_from = ("name",), config = "english"),
  indexes = [Models.Index(fields = ("search_vector",), method = "gin", name = "race_search_vector_gin")],
)
```

See also [`search_vector_expression`](@ref), which indexes a document computed at query time instead.
"""
function SearchVectorField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:SearchVectorField), kwargs)
  generated_from, config, weights = _generated_search_vector_kwargs(
    get(kwargs, :generated_from, nothing), get(kwargs, :config, nothing), get(kwargs, :weights, nothing))
  generated_from !== nothing && db_default !== nothing && throw(_fielderr(
    "SearchVectorField: a generated column (generated_from) has no db_default: PostgreSQL computes " *
    "every row's document from its columns (#1032)."))

  # A `tsvector` literal is stored rewritten (`'monaco:1'` reads back as `'monaco':1`, `'b a'` as
  # `'a' 'b'`), so a declared default would plan a `SET DEFAULT` on every `makemigrations`.
  # Normalizing it here would mean parsing tsvector syntax in Julia — emulation — so it is refused.
  get(kwargs, :default, nothing) === nothing || throw(FieldValidationError(
    "SearchVectorField takes no default: a document comes from each row's own text, through " *
    "update(\"search_vector\" => SearchVector(…)). Declare the column null = true and fill it that way (#1021)."))

  return sSearchVectorField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    nothing, # default
    editable,
    "TSVECTOR",
    format_tsvector_sql,
    generated_from, config, weights,
    db_default
  )
end

# A column name `generated_from` takes: an identifier, quoted into the expression and never escaped.
# The same pattern as `search_vector_expression`'s (`Models._SEARCH_COLUMN_RE`), restated because
# that constant is defined after this file is included.
const _GENERATED_COLUMN_RE = r"\A[A-Za-z_][A-Za-z0-9_]*\z"

# `generated_from` / `config` / `weights`, checked and normalised (#1032). A tuple or vector of strings
# becomes a `Tuple{Vararg{String}}`, which `Model_to_str` prints back as a tuple the constructor
# accepts. The config and the labels go through the Kernel checks the query uses, re-raised as
# `FieldValidationError` so the constructor reports one category.
function _generated_search_vector_kwargs(from, config, weights)
  if from === nothing
    (config === nothing && weights === nothing) || throw(_fielderr(
      "SearchVectorField: config and weights describe a generated column; give generated_from too, or " *
      "drop them (#1032)."))
    return nothing, nothing, nothing
  end
  _strings(name, v) = (v isa Union{Tuple, AbstractVector} && all(x -> x isa AbstractString, v)) ?
    Tuple(String(x) for x in v) :
    throw(_fielderr("SearchVectorField: $(name) is a tuple or vector of strings, got $(repr(v)) (#1032)."))
  columns = _strings("generated_from", from)
  isempty(columns) && throw(_fielderr("SearchVectorField: generated_from names at least one column (#1032)."))
  for c in columns
    occursin(_GENERATED_COLUMN_RE, c) || throw(_fielderr(
      "SearchVectorField: generated_from takes database column names (letters, digits and " *
      "underscores); got $(repr(c)) (#1032)."))
  end
  allunique(columns) || throw(_fielderr("SearchVectorField: generated_from names a column twice (#1032)."))
  config === nothing && throw(_fielderr(
    "SearchVectorField: a generated column needs a config, such as config = \"english\": PostgreSQL " *
    "computes a generated column only from an expression that does not depend on a server setting (#1032)."))
  # Lower-cased: `'English'::regconfig` reads the name as an unquoted identifier and folds it, so the
  # two spellings are one config — and PostgreSQL prints it back folded, which `inspectdb` re-renders
  # and hashes against the column's marker (#1032).
  cfg = try
    lowercase(ts_config_name(config))
  catch e
    e isa InvalidValueError || rethrow()
    throw(_fielderr("SearchVectorField: config is the name of a text-search config, such as \"english\" " *
                    "or \"pg_catalog.portuguese\"; got $(repr(config)) (#1032)."))
  end
  weights === nothing && return columns, cfg, nothing
  labels = _strings("weights", weights)
  length(labels) == length(columns) || throw(_fielderr(
    "SearchVectorField: weights gives one label per generated_from column; got $(length(labels)) for " *
    "$(length(columns)) (#1032)."))
  for w in labels
    w in TS_WEIGHTS || throw(_fielderr(
      "SearchVectorField: a weight is \"A\", \"B\", \"C\" or \"D\"; got $(repr(w)) (#1032)."))
  end
  return columns, cfg, labels
end

"""
    generated_sql(field) -> Union{String, Nothing}

The expression a generated column is computed from, with every column quoted, or `nothing` for a
column that is not generated (#1032). Rendered by the Kernel writer the query's `SearchVector` uses.
"""
generated_sql(::PormGField)::Union{String, Nothing} = nothing
# `generated_from` and `weights` are `Tuple{Vararg{String}}`, an abstract type, so each is copied into
# a `Vector{String}` by a loop here before the writer is called: a comprehension over the tuple, a call
# with it or a helper taking it is dynamic (#1599, layer 3). The text is the same.
function generated_sql(f::sSearchVectorField)::Union{String, Nothing}
  from = f.generated_from
  from === nothing && return nothing
  columns = String[]
  for c in from
    push!(columns, string('"', c::String, '"'))
  end
  w = f.weights
  w === nothing && return ts_generated_document_sql(columns, f.config, nothing)
  weights = String[]
  for x in w
    push!(weights, x::String)
  end
  return ts_generated_document_sql(columns, f.config, weights)
end

# Whether PostgreSQL computes the column, so PormG never writes it (#1032).
is_generated_field(f)::Bool = generated_sql(f) !== nothing

"""
    format_tsvector_sql(value) -> Union{String, Missing}

`SearchVectorField`'s formatter (#1021): a document is its `tsvector` text, a `String`, which
PostgreSQL parses as a `tsvector` literal. Its own function rather than `format_text_sql`, because a
pattern lookup decides by the formatter whether a column reads as text (`_pattern_text_kind`), and
this one is refused there.
"""
format_tsvector_sql(value::Union{Missing, Nothing}) = missing
format_tsvector_sql(value::AbstractString)::String = String(value)
format_tsvector_sql(value) = throw(InvalidValueError(
  "A SearchVectorField value is a document as tsvector text (a String), got a $(typeof(value)). To " *
  "build it from text columns, update the column with a SearchVector: " *
  "update(\"search\" => SearchVector(\"name\"; config = \"english\")).", :type))

# ============================================================================
# URL Field
# ============================================================================

mutable struct sURLField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  max_length::Int
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    URLField(; kwargs...)

A field for storing URLs, validated against a basic URL pattern.

Maps to `VARCHAR(max_length)` in the database. Values are validated to start
with `http://`, `https://`, or `ftp://`.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `max_length::Int = 200`: Maximum number of characters allowed
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `default::Union{String, Nothing} = nothing`: Default URL value
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = true`: Whether the field should be editable in forms

# Database Mapping
- **PostgreSQL Type**: VARCHAR(max_length)
- **SQLite Type**: TEXT(max_length)

# Examples
```julia
Circuit::Models.ModelType = Models.Model(
    id = IDField(),
    name = CharField(max_length=200),
    wiki_url = URLField(null=true, blank=true, verbose_name="Wikipedia Link")
)
```
"""
function URLField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:URLField), kwargs)

  max_length = get(kwargs, :max_length, 200)
  default = get(kwargs, :default, nothing)

  max_length = _int_kwarg("URLField", "max_length", max_length; strings = true)   # #614, #646
  max_length < 1 && throw(_fielderr("The max_length must be greater than 0"))

  default = _default_string("URLField", default)     # #612

  return sURLField(
    verbose_name,
    false, # primary_key
    max_length,
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "VARCHAR",
    format_text_sql, db_default
  )
end

# ============================================================================
# Slug Field
# ============================================================================

mutable struct sSlugField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  max_length::Int
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    SlugField(; kwargs...)

A field for storing URL-friendly slug strings.

Slugs may contain only lowercase letters, numbers, hyphens, and underscores.
Maps to `VARCHAR(max_length)` in the database. Typically used for
human-readable URL fragments derived from titles or names.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `max_length::Int = 50`: Maximum number of characters allowed
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = true`: Whether to create a database index on this field (true by default for slugs)
- `default::Union{String, Nothing} = nothing`: Default slug value
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = true`: Whether the field should be editable in forms

# Database Mapping
- **PostgreSQL Type**: VARCHAR(max_length)
- **SQLite Type**: TEXT(max_length)

# Examples
```julia
Race::Models.ModelType = Models.Model(
    id = IDField(),
    name = CharField(max_length=200),
    slug = SlugField(unique=true, verbose_name="URL Slug")
)
```
"""
function SlugField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:SlugField), kwargs)

  max_length = get(kwargs, :max_length, 50)
  default = get(kwargs, :default, nothing)

  max_length = _int_kwarg("SlugField", "max_length", max_length; strings = true)   # #614, #646
  max_length > 255 && throw(_fielderr("The max_length must be less than or equal to 255"))
  max_length < 1 && throw(_fielderr("The max_length must be greater than 0"))

  default = _default_string("SlugField", default)    # #612

  return sSlugField(
    verbose_name,
    false, # primary_key
    max_length,
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "VARCHAR",
    format_text_sql, db_default
  )
end

# ============================================================================
# JSON Field
# ============================================================================

mutable struct sJSONField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  db_default::DbDefault
end

"""
    JSONField(; kwargs...)

A field for storing JSON-encoded data.

Maps to PostgreSQL's native `JSONB` type (binary JSON with indexing support)
and stores as `TEXT` in SQLite. Values are validated as parseable JSON before
being sent to the database.

# Keyword Arguments
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values
- `db_index::Bool = false`: Whether to create a database index on this field
- `default::Union{String, Nothing} = nothing`: Default JSON value as a string
- `db_default::Union{String, NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). `"CURRENT_TIMESTAMP"` and `"CURRENT_DATE"` render on every engine; any other expression must name its engine — `(postgres = "now()",)`, with `sqlite` and `mysql` keys beside it — and raises `BackendCapabilityError` on an engine it does not name rather than emitting DDL that engine would reject. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = true`: Whether the field should be editable in forms

# Database Mapping
- **PostgreSQL Type**: JSONB
- **SQLite Type**: TEXT

# Examples
```julia
Race::Models.ModelType = Models.Model(
    id = IDField(),
    name = CharField(max_length=200),
    metadata = JSONField(null=true, blank=true, verbose_name="Extra Data")
)
```

# Notes
- Values must be valid JSON strings when passed as strings.
- Dict and Vector values are automatically serialized to JSON strings.
- PostgreSQL JSONB supports GIN indexing for efficient key/value lookups.
"""
function JSONField(; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:JSONField), kwargs)

  default = get(kwargs, :default, nothing)

  # Validate JSON format for string defaults (validate_default won't invoke the
  # converter when the value already matches Union{String, Nothing}). A collection default takes the
  # same arm (#954), so a NUL is reported with its reason: `validate_default`'s `catch` called it "Expected type: …"
  # until #1968, a reason the caller cannot act on.
  if default isa Union{AbstractString, AbstractDict, AbstractVector, NamedTuple}
    # `format_json_sql` raises InvalidValueError — correct on the insert/update path, but here the
    # caller's mistake is the `default=` kwarg at model-definition time. Re-raise as
    # FieldValidationError so every field constructor reports the same category (#239);
    # validate_default (the `else` branch) already does this for non-String defaults.
    default = try
      format_json_sql(default)
    catch e
      (e isa InterruptException || e isa StackOverflowError) && rethrow()   # #472
      e isa InvalidValueError && throw(FieldValidationError("Invalid default value for JSONField: $(e.reason)"))
      default isa AbstractString && rethrow()
      # Any other failure serializing a collection (a type's own `lower` that throws no `ArgumentError`) keeps the
      # report it had before #954: `validate_default` raises it as a FieldValidationError.
      validate_default(default, Union{String, Nothing}, "JSONField", x -> format_json_sql(x))
      rethrow()
    end
  else
    default = validate_default(default, Union{String, Nothing}, "JSONField", x -> format_json_sql(x))
  end

  return sJSONField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "JSONB",
    format_json_sql, db_default
  )
end

# ============================================================================
# Array field (#28)
# ============================================================================

# The fields an `ArrayField` can hold, closed (#1599, layer 3): `sArrayField.base_field` and
# `ArrayFormatter.base` are typed with it rather than the abstract `PormGField`, so reading an element
# field's slot resolves at compile time. `array_element_kind` below gives each member its kind, and a
# nested `ArrayField` is not a member.
const ArrayElementField = Union{sCharField, sURLField, sSlugField, sTextField, sEmailField, sIntegerField,
  sBigIntegerField, sFloatField, sDecimalField, sBooleanField, sDateField, sDateTimeField, sUUIDField}

"""
    array_element_kind(base::PormGField) -> Union{CanonicalType, Nothing}

The canonical kind of one element of an `ArrayField(base)`, or `nothing` when `base` cannot be an
array element. This is the one table of what an `ArrayField` may hold.

Kept equal to what the migration compiler reads back from the rendered column type by a unit test
(`parse_canonical_type(_get_column_type(ArrayField(b)))` must be `CArray(array_element_kind(b))` for
every base listed here), so a base whose DDL changes cannot drift from its element codec silently.

Left out on purpose: keys and relations (no array form); `PositiveIntegerField`/
`PositiveSmallIntegerField` (their `>= 0` CHECK has no per-element form); `JSONField`, `BinaryField`,
`DurationField`, `TimeField` (the drivers decode their array elements differently, the #581 shape);
`ImageField`/`FileField`/`PasswordField` (write-side behaviour of their own); the network fields; and
`ArrayField` itself — `format_type` prints `integer[][]` as `integer[]`, so a nested array could not
be told apart from a flat one by the migration planner.

Two methods (#1599, layer 3): one over `ArrayElementField`, the fields that can be elements, and a
`nothing` fallback for every other field. A call on an `sArrayField`'s `base_field` (typed
`ArrayElementField`) then matches exactly one method. With one method per element type, that call
matched thirteen, more than the compiler resolves statically, so it dispatched at run time. The Django
importer asks which method a field type reaches (`Migrations._array_element_kind_defined`), and its
answer is unchanged.
"""
@noinline function array_element_kind(f::ArrayElementField)::_ArrayElementKind
  f isa sCharField && return CVarChar(f.max_length)
  f isa sURLField && return CVarChar(f.max_length)
  f isa sSlugField && return CVarChar(f.max_length)
  f isa sTextField && return CText()
  f isa sEmailField && return CText()   # rendered `text` on PostgreSQL (no length), see `Dialect._get_column_type`
  f isa sIntegerField && return CInt32()
  f isa sBigIntegerField && return CInt64()
  f isa sFloatField && return CFloat64()
  f isa sDecimalField && return CDecimal(f.max_digits, f.decimal_places)
  f isa sBooleanField && return CBool()
  f isa sDateField && return CDate()
  f isa sDateTimeField && return CDateTime(f.type == "TIMESTAMPTZ")
  f isa sUUIDField && return CUUID()
  # Every member has its arm above, so nothing reaches this point. A member added to `ArrayElementField`
  # without an arm would, and its `nothing` fails the return type.
end
array_element_kind(::PormGField) = nothing

"""
    ArrayFormatter(base, kind, size)

The formatter of an `ArrayField`: a callable `Function` (it fills the field's `formatter` slot like
every other formatter) that turns a vector into a [`PormGArrayLiteral`](@ref). Each element goes
through `base`'s own formatter first — so an `ArrayField(IntegerField())` refuses `"abc"` with the
same reason an `IntegerField` does — and is then converted to its `kind` value and printed. A struct
rather than a closure so `Model_to_str`, `display` and the kwargs snapshot can name it
(`nameof` → `format_array_sql`) and read the base field back off it.
"""
struct ArrayFormatter <: Function
  base::ArrayElementField    # #1599: closed, and `kind` is `array_element_kind(base)`
  kind::_ArrayElementKind
  size::Union{Int, Nothing}
end
Base.nameof(::ArrayFormatter) = :format_array_sql

function (f::ArrayFormatter)(value)
  (value === missing || value === nothing) && return missing
  value isa PormGArrayLiteral && return value
  # A String is an array literal — the form a `default=` is stored in, and the one the insert path
  # hands back here to fill a missing column. Its elements are read into `kind` values first, so they
  # reach the base formatter as the typed values it takes rather than as PostgreSQL's spelling of them.
  elems = value isa AbstractString ?
    Any[e === nothing ? nothing : pg_array_element_value(f.kind, e) for e in parse_pg_array_literal(value)] :
    _pg_array_elements(value)
  f.size !== nothing && length(elems) > f.size &&
    throw(InvalidValueError("this ArrayField holds at most $(f.size) elements (size = $(f.size)), got $(length(elems)).", :range))
  return PormGArrayLiteral(print_pg_array_literal(_array_element_texts(f, elems)))
end

# The elements' texts, behind a barrier at the element vector's type (#1844): a `Vector{Int64}` from an array lookup reads
# each element as an `Int64`, so the base formatter and the element conversion are called at their types.
function _array_element_texts(f::ArrayFormatter, elems::AbstractVector)::Vector{Union{Nothing, String}}
  texts = Vector{Union{Nothing, String}}(undef, length(elems))
  for (i, el) in enumerate(elems)
    if el === nothing || el === missing
      f.base.null ||
        throw(InvalidValueError("element $i is null, and this ArrayField's base field does not allow null elements (declare it with null = true).", :other))
      texts[i] = nothing
      continue
    end
    (el isa Union{AbstractArray, Tuple} && !(el isa AbstractString)) &&
      throw(InvalidValueError("element $i is a $(typeof(el)): an ArrayField holds a one-dimensional array, so an element cannot be a collection.", :type))
    texts[i] = try
      _array_element_text(f, el)
    catch e
      (e isa InterruptException || e isa StackOverflowError) && rethrow()   # #472
      # The base formatters cover their own types; one handed another type (`format_bool_sql("t")`)
      # has no method for it. Either way the reason belongs to the element, so say which one.
      reason = e isa InvalidValueError ? e.reason :
               e isa MethodError ? "a $(typeof(el)) is not a valid $(_pg_kind_label(f.kind)) value" : rethrow()
      throw(InvalidValueError("element $i of the array: $(rstrip(reason, '.')).",
                              e isa InvalidValueError ? e.kind : :type))
    end
  end
  return texts
end

# One element's text: the base field's formatter, then the conversion to the element's `kind` value and its text.
#
# A float into a numeric element converts through its shortest text (`string`, `1.1`), not the formatter's 17 significant
# digits (`1.1000000000000001`), which is the noise a declared `default = [1.1]` would otherwise carry into the DDL and
# every literal. The formatter still runs first, so it still refuses what it refuses. The IEEE types by name: under
# Decimals 0.4 a `Decimal` is an `AbstractFloat` too, and its text is not a plain number. `string`, not `repr`:
# `repr(1.5f0)` is `"1.5f0"`.
#
# The base field's `formatter` slot is typed `Function` and `kind` is a union of ten, so the call is made at the pair's
# concrete types (#1844): one arm per (formatter, kind) pair the element fields declare (`array_element_kind`), each a
# static call in a trimmed image. Any other pair (a formatter of the caller's own) takes the open arm, the call as before
# through `apply_formatter`. A walk of its own on purpose: arms on the shared formatter walk (`apply_formatter`,
# `_format_literal_value`) fan out into every formatter for each value type (#1843's precompile blowup).
@inline function _array_element_text(f::ArrayFormatter, el)::String
  g = f.base.formatter
  k = f.kind
  if g isa typeof(format_number_sql)
    k isa CInt32 && return _array_element_text_at(k, format_number_sql, el)
    k isa CInt64 && return _array_element_text_at(k, format_number_sql, el)
    k isa CFloat64 && return _array_element_text_at(k, format_number_sql, el)
    k isa CDecimal && return _array_element_text_at(k, format_number_sql, el)
  elseif g isa typeof(format_text_sql)
    k isa CVarChar && return _array_element_text_at(k, format_text_sql, el)
    k isa CText && return _array_element_text_at(k, format_text_sql, el)
  elseif g isa typeof(format_date_sql)
    k isa CDate && return _array_element_text_at(k, format_date_sql, el)
  elseif g isa typeof(format_timezone_sql)
    k isa CDateTime && return _array_element_text_at(k, format_timezone_sql, el)
  elseif g isa typeof(format_bool_sql)
    k isa CBool && return _array_element_text_at(k, format_bool_sql, el)
  elseif g isa typeof(format_uuid_sql)
    k isa CUUID && return _array_element_text_at(k, format_uuid_sql, el)
  end
  return _array_element_text_other(f, el)
end
@inline function _array_element_text_at(k::K, g::G, el)::String where {K <: _ArrayElementKind, G <: Function}
  formatted = g(el)
  source = k isa CDecimal && el isa Union{Float16, Float32, Float64} ? string(el) : formatted
  return pg_array_element_text(k, pg_array_element_value(k, source))
end
# The open arm: through `apply_formatter`, whose call into the slot's formatter dispatches at run time (#1599 layer 3).
@noinline function _array_element_text_other(f::ArrayFormatter, @nospecialize(el))::String
  formatted = apply_formatter(f.base.formatter, el)
  source = f.kind isa CDecimal && el isa Union{Float16, Float32, Float64} ? string(el) : formatted
  return pg_array_element_text(f.kind, pg_array_element_value(f.kind, source))
end

# The element bounds the write path checks per element (`QueryBuilder._validate_array_value`) and a
# formatter does not: a text element's `max_length`, a numeric element's `max_digits` and
# `decimal_places`. A scalar `CharField(default = …)` is refused for the same overrun, so an array
# default is too — otherwise the column's DDL default would be refused only by the server, on the
# first insert that relies on it or at `migrate`. Read off the canonical literal, whose element text is
# the value's own (`1.5`, not `1.50`).
function _check_array_default_bounds(base::PormGField, literal::AbstractString)
  for (i, text) in enumerate(parse_pg_array_literal(literal))
    text === nothing && continue
    if hasfield(typeof(base), :max_length) && getfield(base, :max_length) isa Integer &&
       length(text) > getfield(base, :max_length)
      throw(_fielderr("Invalid default value for ArrayField: element $i has length $(length(text)), " *
                      "and the element field's max_length is $(getfield(base, :max_length))."))
    end
    if base isa sDecimalField
      digits = replace(text, r"^-" => "")
      whole, frac = occursin('.', digits) ? split(digits, '.'; limit = 2) : (digits, "")
      nwhole = whole == "0" ? 0 : length(whole)
      if length(frac) > base.decimal_places || nwhole > base.max_digits - base.decimal_places
        throw(_fielderr("Invalid default value for ArrayField: element $i ($text) does not fit the " *
                        "element field's max_digits = $(base.max_digits), decimal_places = $(base.decimal_places)."))
      end
    end
  end
  return nothing
end

mutable struct sArrayField <: PormGField
  verbose_name::Union{String, Nothing}
  primary_key::Bool
  unique::Bool
  blank::Bool
  null::Bool
  db_index::Bool
  db_column::Union{String, Nothing}
  default::Union{String, Nothing}
  editable::Bool
  type::String
  formatter::Function
  base_field::ArrayElementField   # #1599: the closed set `ArrayField` accepts, checked before it is stored
  size::Union{Int, Nothing}
  db_default::DbDefault
end

# The base field describes an ELEMENT, so a keyword that describes a COLUMN has nowhere to go: it
# would be accepted and never rendered. Django ignores them silently; PormG refuses, the #516 stance.
# `null` stays — on a base field it is the element-NULL rule, as in Django.
#
# Named because the Django importer reads the same list (#943): Django ignores these on an element,
# so the importer drops them, with a report, before constructing one. A second copy there would
# drift from this one.
const ARRAY_ELEMENT_COLUMN_KWARGS = (:primary_key, :unique, :db_index, :db_column, :default, :db_default,
                                     :auto_now, :auto_now_add, :auto_add)

function _array_base_field(base)
  base isa PormGField ||
    throw(_fielderr("ArrayField: the first argument must be the element field, e.g. ArrayField(Models.IntegerField()), got $(typeof(base))."))
  kind = array_element_kind(base)
  kind === nothing && throw(_fielderr(
    "ArrayField: a $(chopprefix(String(nameof(typeof(base))), "s")) cannot be an array element. Elements may be CharField, " *
    "TextField, SlugField, EmailField, URLField, IntegerField, BigIntegerField, FloatField, " *
    "DecimalField, BooleanField, DateField, DateTimeField or UUIDField."))
  # Compared against the base type's own constructor defaults, not against `false`: a `SlugField` is
  # `db_index = true` unless told otherwise, and that is not something the user declared.
  baseline = getfield(@__MODULE__, Symbol(chopprefix(String(nameof(typeof(base))), "s")))()
  column_only = String[]
  for k in ARRAY_ELEMENT_COLUMN_KWARGS
    hasfield(typeof(base), k) || continue
    isequal(getfield(base, k), getfield(baseline, k)) || push!(column_only, String(k))
  end
  isempty(column_only) || throw(_fielderr(
    "ArrayField: the element field declares $(join(("`$k`" for k in column_only), ", ")), which " *
    "describe$(length(column_only) == 1 ? "s" : "") a column, not an element, and would never be " *
    "rendered. Declare it on the ArrayField instead, or remove it."))
  return kind
end

"""
    ArrayField(base_field; size = nothing, kwargs...)

A one-dimensional PostgreSQL array of `base_field` values — Django's `ArrayField`, from
`django.contrib.postgres.fields`. `ArrayField(Models.CharField(max_length = 10))` is a
`character varying(10)[]` column.

Values are written and read as a Julia `Vector`. A read returns `Vector{T}`, `T` being what a scalar
read of the base field returns (`Int32` for `IntegerField`, `String` for the text fields and
`UUIDField`, `Decimal` for `DecimalField`, a UTC `ZonedDateTime` for a `timestamptz`), or
`Vector{Union{Missing, T}}` when an element is NULL. Each element is validated as the base field
validates a value, before the server sees it. A NULL element is refused unless the base field is
declared `null = true`.

**PostgreSQL only.** SQLite has no array type, and PormG does not emulate one: creating or altering a
SQLite table with this field raises `BackendCapabilityError`.

The element field describes an element, so it takes only `null` and its type modifiers
(`max_length`, `max_digits`, `decimal_places`, `type`); a column keyword on it (`unique`,
`db_index`, `default`, …) is refused with `FieldValidationError`. Elements may be `CharField`,
`TextField`, `SlugField`, `EmailField`, `URLField`, `IntegerField`, `BigIntegerField`, `FloatField`,
`DecimalField`, `BooleanField`, `DateField`, `DateTimeField` or `UUIDField`. A nested `ArrayField`
is not supported.

# Keyword Arguments
- `size::Union{Int, Nothing} = nothing`: the most elements a value may have, checked by PormG on every write (PostgreSQL does not enforce a declared size, and does not keep it, so it is not part of the schema)
- `verbose_name::Union{String, Nothing} = nothing`: A human-readable name for the field
- `unique::Bool = false`: Whether values in this field must be unique across all records
- `blank::Bool = false`: Whether the field can be left blank in forms
- `null::Bool = false`: Whether the database column can store NULL values (the whole array; see above for elements)
- `db_index::Bool = false`: Whether to create a database index on this field
- `default = nothing`: Default array — a `Vector` or a `Tuple` (`default = Int[]` is Django's `default = list`), or an array literal String. Stored as its canonical literal (`"{1,2}"`), so it is never a shared mutable vector. A function is refused
- `db_default::Union{NamedTuple, Nothing} = nothing`: A database-side expression default, rendered verbatim into the DDL (#496). Pin it to PostgreSQL — `(postgres = "ARRAY[]::integer[]",)`. Mutually exclusive with `default`. Full rules: the *Column defaults* section of the Schema Conventions guide
- `editable::Bool = true`: Whether the field should be editable in forms

# Database Mapping
- **PostgreSQL Type**: the base field's type followed by `[]` (`integer[]`, `character varying(10)[]`)
- **SQLite**: none — rendering the column raises `BackendCapabilityError` (see above)

# Examples
```julia
Race_strategy::Models.ModelType = Models.Model("race_strategy",
  id             = Models.IDField(),
  raceid         = Models.ForeignKey("Race"),
  tyre_compounds = Models.ArrayField(Models.CharField(max_length = 12); size = 6),
  pit_laps       = Models.ArrayField(Models.IntegerField(), default = Int[]),
)
```
"""
function ArrayField(base_field; kwargs...)
  (; verbose_name, unique, blank, null, db_index, db_column, editable, db_default) =
    _common_kwargs(Val(:ArrayField), kwargs)

  kind = _array_base_field(base_field)
  size = get(kwargs, :size, nothing)
  if size !== nothing
    size = _int_kwarg("ArrayField", "size", size)
    size >= 1 || throw(_fielderr("ArrayField: 'size' must be at least 1, got $(size)."))
  end
  formatter = ArrayFormatter(base_field, kind, size)

  default = get(kwargs, :default, nothing)
  if default !== nothing
    default isa Function && throw(_fielderr(
      "ArrayField: 'default' must be a value, not a function: write `default = Int[]` for Django's " *
      "`default = list`. PormG stores the default as text, so it is never one shared mutable vector."))
    default = try
      formatter(default).literal
    catch e
      e isa InvalidValueError || rethrow(e)
      throw(FieldValidationError("Invalid default value for ArrayField: $(e.msg)"))
    end
    _check_array_default_bounds(base_field, default)
  end

  return sArrayField(
    verbose_name,
    false, # primary_key
    unique,
    blank,
    null,
    db_index,
    db_column,
    default,
    editable,
    "ARRAY",
    formatter,
    base_field, size, db_default
  )
end
