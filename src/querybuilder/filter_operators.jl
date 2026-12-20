# Rendering the specialised lookup operators (#130): JSON paths and operators, network (`inet`)
# operators, array operators, and the sargable rewrite of a date-bucket filter (`@yyyy_mm`,
# `@year`, …) into a range on the column.

# #1611 — a `Dialect` operator chosen by the name a filter carries (`@jcontains`, `@net_contains`,
# `@acontains`, `@icontains`, …), as one branch per name, generated at definition time from the
# operator's family list in `constants.jl`. It was `getfield(Dialect, Symbol(op))(…)`: a binding looked
# up by a name at run time, which a static compiler cannot follow (`juliac --trim`, #1599). Each branch
# is a direct call, and the family list stays the one place a name is admitted. A name outside the list
# never reaches here: each caller routes by membership first.
for (fname, ops) in ((:_json_operator_sql, JSON_CONTAINMENT_OPERATORS),
                     (:_network_operator_sql, NETWORK_LOOKUP_OPERATORS),
                     (:_array_operator_sql, ARRAY_CONTAINMENT_OPERATORS),
                     (:_pattern_operator_sql, PATTERN_LOOKUP_OPERATORS))
  arms = [:(op == $(String(o)) && return Dialect.$(Symbol(o))(conn, column, ph)) for o in ops]
  # #1599 layer 5: each family takes the engine unspecialized at the split union (`ConnType`), as its `Dialect`
  # renderers take theirs (`@nospecialize(conn::T)` on every method), so each arm is a static call over the
  # engines. Specialized on the engine, `_pattern_operator_sql(::String, ::SQLiteConnectionPool, …)` had no
  # compiled target in a trimmed image: the read stopped at `name__@icontains`. The JSON, network and array
  # families followed (#1838 decision 2), so an engine without the feature raises its `BackendCapabilityError`
  # through the barrier (`_capability_error_at`) in a trimmed binary too, not a `MissingCodeError`.
  @eval function $fname(op::AbstractString, @nospecialize(conn::ConnType), column, ph)
    $(arms...)
    throw(FilterError("Invalid filter operator: $(op) is not a supported operator."))
  end
end

# Coerce a JSON numeric-comparison RHS to an actual Julia number, so BOTH dialects compare
# numerically (PostgreSQL casts the extracted text `::numeric`; SQLite's json_extract returns a
# native number). Binding a string here would make SQLite compare number-vs-text and silently
# invert every comparison.
#
# #988: the RHS is bound, so a refusal is an `InvalidValueError` with the reason alone; the caller
# locates it through `_locate_filter_refusal`, as a formatter refusal is.
function _json_numeric_rhs(value)
  value isa Bool && return Int(value)
  value isa Integer && return value
  value isa AbstractFloat && return _json_finite(value)
  s = strip(string(value))
  # Base 10 only, as on every other numeric path (#773): the bare parsers read `"0x10"` as 16.
  Models.is_base10_number(s) ||
    throw(InvalidValueError("A numeric JSON comparison requires a base-10 number", :format))
  n = tryparse(Int, s); n !== nothing && return n
  f = tryparse(Float64, s); (f !== nothing && isfinite(f)) && return f
  # Base-10 text that overflows `Float64` (`"1e400"`) parses to `Inf`: refused rather than bound as a
  # value the caller never wrote. A non-finite `Float64` the caller passes is refused too (#1091).
  throw(InvalidValueError("A numeric JSON comparison requires a finite number", :range))
end

# #1091: a non-finite float is not a JSON number, so a comparison against one has no meaning to
# give: an INVALID VALUE, refused on every engine and every operator (#1167), as `format_number_sql`
# refuses one for a numeric column. Left to the engines, `"payload__wins__@gte" => NaN` selected
# different rows on each (a `numeric` `NaN` orders above every number; a `NaN` bound as `NULL` matches
# nothing).
_json_finite(value::AbstractFloat) = isfinite(value) ? value :
  throw(InvalidValueError("A numeric JSON comparison requires a finite number", :range))

# #27: render a comparison against a JSON path lookup (e.g. `payload__driver`). The RHS binds
# dialect-aware — NOT through the JSON field's formatter (which would reject a plain string like
# "hamilton"):
#   - PostgreSQL `#>>` always yields TEXT, so equality binds text and `<`/`>` cast the LHS
#     `::numeric`.
#   - SQLite `json_extract` returns the value's NATIVE type, so equality binds the raw Julia value
#     (a JSON number stays a number → `5 = 5`, not `5 = '5'`) and comparisons need no cast.
#   - MySQL reads text, as PostgreSQL does, and compares that text with a bound number as a double,
#     so `<`/`>` need no cast there (`_json_numeric_operand`).
# It renders `ISNULL`, `=`, `!=`/`<>` and the four orderings, and refuses every other operator
# (`_JSONKeyOperator`, `json_key_refusal.jl`) — for the key and for everything that holds its value (#1499).
function _render_json_lookup_comparison(v::SQLTypeOper, column::String, instruc::SQLInstruction)::String
  # #596: a JSON path lookup (`payload__kind`) is a bare path, so admitting a flat `Vector{UInt8}` at
  # parse made it reachable here — and this is the one arm where it was SILENT: the PostgreSQL branch
  # does `string(v.values)`, which stringified the payload's Julia `repr` into
  # `#>> '{"kind"}' = 'UInt8[0x01, 0x02]'` — valid SQL, zero rows, no error. A JSON value is never a
  # byte payload, so the refusal is unconditional.
  _guard_vector_equality(v, nothing)
  return _render_json_key_comparison(v.operator, _oper_literal(v), column, _filter_path_label(v), instruc)
end

# The comparison itself, for the filter pair above and for an expression comparison over the key
# (`F("payload__n") == 5`, #1511), so the two cannot bind or refuse differently. `label` names the key
# in a refusal.
function _render_json_key_comparison(op::AbstractString, value, column::String, label::String,
                                     instruc::SQLInstruction)::String
  # #811: the same silent arm, reached by a column expression. `"payload__kind" => F("grid")` bound
  # the `FExpression`'s `repr` as text on PostgreSQL — zero rows, no error — while SQLite refused it as
  # an unbindable value. Comparing extracted JSON against a column needs a per-engine cast nobody has
  # designed, so it is refused on both engines. It has to be here, not at parse: whether a path is a
  # JSON path is only known once its column resolves. `@isnull` never gets this far (#808's parse check).
  value isa SQLType && throw(_json_key_refusal(_JSONKeyColumnRHS(label)))
  as_text = _json_path_extracts_text(instruc.connection)
  if op == "ISNULL"
    # Render IS NULL directly — the shared ISNULL() rejects any column containing "(", which a
    # legitimate SQLite json_extract(...) expression trips.
    return string(column, value == true ? " IS NULL" : " IS NOT NULL")
  elseif op in ("=", "!=", "<>")
    # #1091: `<> NaN` is not a JSON comparison either (as text it is every row, as `NULL` none).
    value isa AbstractFloat && try
      _json_finite(value)
    catch e
      _locate_filter_refusal(e, label, nothing)
    end
    # PG: bind text (LHS is text). SQLite: bind the native value (LHS keeps its JSON type).
    ph = add_parameter!(instruc, as_text ? string(value) : value)
    return string(column, " ", op, " ", ph)
  elseif op in (">", ">=", "<", "<=")
    lhs = _json_numeric_operand(instruc.connection, column)
    rhs = try
      _json_numeric_rhs(value)
    catch e
      _locate_filter_refusal(e, label, nothing)
    end
    ph = add_parameter!(instruc, rhs)
    return string(lhs, " ", op, " ", ph)
  else
    throw(_json_key_refusal(_JSONKeyOperator(op, label)))
  end
end

# The refusals above (#811, #1499) are positions of `json_key_refusal.jl` (#1531).

# #27: render a JSONB containment/overlap operator (@>, ?, ?|, ?&). The LHS must be a JSON COLUMN
# (terminal), not a nested key path. Binds the RHS per operator (jsonb document / text key /
# text[] key array) and dispatches to the per-dialect Dialect renderer (PG emits the operator;
# SQLite throws PG-only).
function _render_json_operator(v::SQLTypeOper, column::String, instruc::SQLInstruction)::String
  col = _oper_column(v)
  col_as = isa(col, SQLTypeField) ? col._as : nothing
  # #474: the memo is keyed by namespace, the MESSAGE by what the caller wrote.
  col_key = isa(col, SQLTypeField) ? memo_key(col) : nothing
  if memo_json_lookup(instruc, col_key)
    throw(FilterError("The \e[31m@$(v.operator)\e[0m operator applies to a JSON column, not a nested key path (\e[31m$(col_as)\e[0m); this is not supported in v1."))
  end
  base = _resolve_json_operator_field(v, instruc)
  (base !== nothing && Models.is_json_field(base)) ||
    throw(FilterError("The \e[31m@$(v.operator)\e[0m operator requires a JSONField column; \e[31m$(something(col_as, "the target"))\e[0m is not JSON."))
  op = v.operator
  values = _oper_literal(v)
  # #1599 layer 5: the value is the filter's, untyped; each bind reads it at its type (`_json_document_text`,
  # `_json_key_text`, `_json_key_strings`) and binds the result through `_add_parameter_at`, the same calls on the same
  # values, so the bound text and every refusal are as before. Over the untyped value each call dispatched at run time,
  # which a trimmed image has no code for: the trimmed `payload__@jcontains` stopped at the bind, before the renderer.
  ph = if op == "jcontains"
    _add_parameter_at(instruc, _json_document_text(values), "jsonb")
  elseif op == "has_key"
    add_parameter!(instruc, _json_key_text(values))
  else  # has_any_keys / has_keys
    values isa AbstractVector ||
      throw(FilterError("The \e[31m@$(op)\e[0m operator requires an array of keys, e.g. filter(\"col__@$(op)\" => [\"a\", \"b\"]); got a single value."))
    _add_parameter_at(instruc, _json_key_strings(values), "text[]")
  end
  return _json_operator_sql(op, instruc.connection, column, ph)
end

# `Models.format_json_sql(v)` for `@jcontains`'s document, read at the types a JSON document holds (#1599 layer 5); any
# other value takes the call behind `@noinline`, as before.
@noinline function _json_document_text(@nospecialize(v))
  v isa Dict{String, Any} && return Models.format_json_sql(v)
  v isa Dict{String, String} && return Models.format_json_sql(v)
  v isa Dict{String, Int64} && return Models.format_json_sql(v)
  v isa Dict{String, Bool} && return Models.format_json_sql(v)
  v isa Dict{String, Float64} && return Models.format_json_sql(v)
  v isa Vector{Any} && return Models.format_json_sql(v)
  v isa Vector{String} && return Models.format_json_sql(v)
  v isa Vector{Int64} && return Models.format_json_sql(v)
  v isa String && return Models.format_json_sql(v)
  return _json_document_text_other(v)
end
@noinline _json_document_text_other(@nospecialize(v)) = Models.format_json_sql(v)

# `string(v)` for `@has_key`'s key (#1599 layer 5): a `String`, a `Symbol` or an integer at its type; anything else as
# before.
@noinline function _json_key_text(@nospecialize(v))::String
  v isa String && return string(v)
  v isa Symbol && return string(v)
  v isa Int64 && return string(v)
  return _json_key_text_other(v)
end
@noinline _json_key_text_other(@nospecialize(v))::String = string(v)

# `String.(v)` for `@has_any_keys`/`@has_keys`'s keys (#1599 layer 5), at the vector types a list of keys comes as;
# any other vector as before (a key that is no string raises what it raised, and an empty one keeps the element type
# `String.(v)` gives it, `Union{}` for an `Int[]`: no return annotation converts it).
@noinline function _json_key_strings(@nospecialize(v))
  v isa Vector{String} && return String.(v)
  v isa Vector{Any} && return _json_key_strings_any(v)
  v isa Vector{Symbol} && return String.(v)
  return _json_key_strings_other(v)
end
# A `Vector{Any}` of keys: each `String` as it is, any other element through `String(x)`, which raises what it raised.
function _json_key_strings_any(v::Vector{Any})::Vector{String}
  out = Vector{String}(undef, length(v))
  for (i, x) in enumerate(v)
    out[i] = x isa String ? x : _json_key_string_other(x)
  end
  return out
end
@noinline _json_key_string_other(@nospecialize(x))::String = String(x)
@noinline _json_key_strings_other(@nospecialize(v)) = String.(v)

# #904: render a PostgreSQL network operator (`<<`, `<<=`, `>>`, `>>=`, `&&`, `family()`,
# `masklen()`). The left-hand side must be a `GenericIPAddressField` or `CIDRField` column — the
# model's own or a joined path's terminal field — which is the same evidence a pattern lookup reads
# (`_pattern_text_kind`). A projection alias never gets here from a filter
# (`_ALIAS_UNSUPPORTED_OPERATORS`), and a `When` condition on one has no field, so it is refused below.
#
# The containment operand binds through `format_inet_network_sql`, not the column's own formatter: it
# is a network, which `format_inet_sql` refuses, and its host bits may be set, which `format_cidr_sql`
# refuses. It binds typed (`::inet`), because `<<` is ambiguous on an untyped parameter; a `cidr` column
# meets it through PostgreSQL's implicit `cidr → inet` cast. A column on the right (`F`, a CTE or a
# joined column) is compared as it is, uncast. Any other expression is refused: none was asked for, and
# an unvalidated one would fail at the server instead.
#
# #1599 layer 5: the operand field is one of the model field types (`_operand_field`), held unspecialized, so the call
# from `_render_filter_oper` has one compiled target; specialized on the field union it had none in a trimmed image.
function _render_network_operator(v::SQLTypeOper, column::String,
                                  @nospecialize(operand_field::Union{Nothing, Models.AnyField}), field_label::String,
                                  instruc::SQLInstruction)::String
  op = v.operator
  # The path the caller wrote, for the messages. Without a field it is a projection alias (reached
  # through a `When` condition) or a transform (`happened__@year`). A transform node keeps neither the
  # caller's `@year` spelling nor a path to quote, so its refusal names the column it transforms and
  # quotes no path, rather than one the caller never wrote or the SQL it renders.
  col = _oper_column(v)
  # Both `String` (#1966): `col.field` is an `AbstractString`, and a message interpolated from it was a run-time
  # `string` call, which a trimmed image ran only while another refusal happened to compile the same signature.
  label::Union{Nothing, String}, subject::String = if operand_field !== nothing
    field_label, field_label
  elseif isa(col, SQLTypeField) && isa(col.field, AbstractString)
    String(col.field), String(col.field)
  elseif isa(col, SQLTypeField) && isa(col.field, SQLTypeFunction) &&
         isa(col.field.column, AbstractString)
    nothing, string(String(col.field.column), ", under a transform,")
  else
    column, column
  end
  where_ = label === nothing ? "Error in filter" : "Error in filter '$(label)__@$(op)'"
  (operand_field !== nothing && _pattern_text_kind(operand_field.formatter) in (:inet, :cidr)) ||
    throw(FilterError("$(where_): the @$(op) lookup requires a GenericIPAddressField " *
                      "or CIDRField column, and $(subject) is not one."))
  value_node = _oper_value_node(v)
  values = _oper_literal(v)
  ph = if isa(value_node, Union{SQLTypeF,SQLTypeCTE,SQLTypeJoined})
    rhs_ref = value_node::Union{FExpression,OuterRefObject,CTEReference,JoinedReference}   # narrowed before the closure captures it
    _on_join_right(() -> _get_filter_query(rhs_ref, instruc), instruc)   # #985: the right side
  elseif isa(value_node, Union{SQLType,SubqueryObject,SQLObjectHandler})
    # The path the caller wrote, built only for this refusal (#1599 layer 5: `label` is one of several types here).
    throw(FilterError("Error in filter '$(label)__@$(op)': the @$(op) lookup takes a value or a column " *
                      "(F(\"…\")), not this expression."))
  elseif op in NETWORK_CONTAINMENT_OPERATORS
    # #1599 layer 5: the formatted network at its type (`_add_parameter_at`), as the date buckets bind theirs.
    _add_parameter_at(instruc, _guarded_format(Models.format_inet_network_sql, values, op, label,
                                               operand_field.type), "inet")
  else  # family / prefixlen
    # #988: the value is bound, so a refusal is an `InvalidValueError`, located like a formatter's.
    # A `Bool` is an `Integer` in Julia, and `true` is not a family (#949's reasoning).
    what = op == "family" ? "4 or 6" : "a whole number from 0 to 128"
    kind, n = _network_int_operand(values, op == "family")
    kind === nothing ||
      throw(with_location(InvalidValueError("The @$(op) lookup takes $(what)", kind);
                          op = "filter", field = label, field_type = _opt_label(operand_field.type)))
    add_parameter!(instruc, n)
  end
  # #1599 layer 5: a bound placeholder is a `String`, so the call into the family is static; a column on the right
  # renders what it renders, and takes the call as before.
  ph isa String && return _network_operator_sql(op, instruc.connection, column, ph)
  return _network_operator_sql_other(op, instruc.connection, column, ph)
end

@noinline _network_operator_sql_other(op::AbstractString, @nospecialize(conn), column::String, @nospecialize(ph)) =
  _network_operator_sql(op, conn, column, ph)

# `@family`/`@prefixlen`'s operand (#1599 layer 5): `(nothing, n)` for an integer the lookup takes (`4`/`6`; `0:128`),
# `(:type, 0)` for a value that is no integer (a `Bool` included, #949), `(:range, 0)` for another integer. An `Int64` is
# read at its type; any other integer is checked by `in` and converted by `Int`, as before.
function _network_int_operand(@nospecialize(values), family::Bool)::Tuple{Union{Nothing, Symbol}, Int}
  (!(values isa Integer) || values isa Bool) && return (:type, 0)
  if values isa Int64
    ok = family ? (values == 4 || values == 6) : (0 <= values <= 128)
    return ok ? (nothing, values) : (:range, 0)
  end
  return _network_int_operand_other(values, family)
end
@noinline function _network_int_operand_other(@nospecialize(values), family::Bool)::Tuple{Union{Nothing, Symbol}, Int}
  allowed = family ? (4, 6) : 0:128
  return values in allowed ? (nothing, Int(values)) : (:range, 0)
end

# Resolve the base PormGField a JSON operator targets: a bare column name lives on the model;
# an FK-reached terminal JSON column was cached in tab_field_cache when `column` resolved.
function _resolve_json_operator_field(v::SQLTypeOper, instruc::SQLInstruction)
  col = _oper_column(v)
  isa(col, SQLTypeField) || return nothing
  fld = col.field
  if fld isa String && !contains(fld, "__")
    return get(instruc.object.model.fields, fld, nothing)
  end
  # #474: the memo key, like every other `tab_field_cache` reader. Missing this one made a JSONB
  # containment operator over a CTE column — `filter(CTE("evc", "payload__@has_key") => "driver")` —
  # miss the entry `_build_row_join` had just written under the namespaced key and fail closed with
  # "evc__payload is not JSON", a shape that rendered before #474. The mirror hazard is worse: with
  # a base-model path spelled the same, the un-namespaced lookup could return the OTHER namespace's
  # field and license a jsonb operator against a CTE's text column.
  return memo_field(instruc, memo_key(col))
end

# #28: render an array containment/overlap lookup (`@acontains` @>, `@contained_by` <@, `@overlap` &&)
# on an `ArrayField` column — a bare one, one reached through a ForeignKey or a CTE, or a slice
# (`tags__0_2`), whose memo entry is the array field itself. Read AFTER `column` renders, which is
# what fills the memo for a joined path.
#
# The value goes through the column's `ArrayFormatter`, so every element is checked and converted by
# the ELEMENT field's own formatter and the whole list binds as ONE array literal — exactly what an
# equality binds — but with the field's `size` lifted: `size` bounds what the column may STORE, and
# `@contained_by`/`@overlap` legitimately ask about a longer list (`"tyre_compounds__@contained_by"
# => [all five compounds]` against a `size = 3` column). No cast: the operators are polymorphic, so
# the server types the parameter from the column, as it does for `=` (measured on both drivers).
function _render_array_operator(v::SQLTypeOper, column::String, instruc::SQLInstruction)::String
  field, _ = _operand_field(v, instruc)
  (field !== nothing && _is_array_field(field)) ||
    throw(FilterError("The \e[31m@$(v.operator)\e[0m lookup requires an ArrayField column; " *
                      "\e[31m$(_array_lookup_label(v))\e[0m is not one."))
  # The parse ladder admits only a vector here (`_check_fixed_shape_lookup` refuses a scalar, and
  # `_check_column_rhs_lookup` a column); this is the fail-safe for a spelling that bypasses it.
  values = _oper_literal(v)
  values isa AbstractVector ||
    throw(FilterError("The \e[31m@$(v.operator)\e[0m lookup takes a list of elements."))
  formatter = field.formatter::Models.ArrayFormatter
  unbounded = Models.ArrayFormatter(formatter.base, formatter.kind, nothing)
  literal = _guarded_array_literal(unbounded, values, _array_lookup_label(v), field.type)
  placeholder = _add_parameter_at(instruc, literal)   # #1599 layer 5: the formatted literal at its type
  return _array_operator_sql(v.operator, instruc.connection, column, placeholder)
end

# An array lookup's list formatted by its column's `ArrayFormatter`, located on refusal as `_guarded_format` locates one
# (#1599 layer 5). `_guarded_format` reached the same `formatter(values)` call through the formatter walk
# (`_format_literal_value` → `Models.apply_formatter`'s `ArrayFormatter` arm) with the list untyped, which a trimmed
# image had no code for (`_apply_lookup_formatter(::Any, ::Vector{Int64}, ::Bool)`). Here the formatter is concrete and
# the list is read at the types an array lookup takes; any other list takes the call behind `@noinline`.
function _guarded_array_literal(formatter::Models.ArrayFormatter, @nospecialize(values), @nospecialize(label),
                                @nospecialize(type_label))
  try
    _array_literal_at(formatter, values)
  catch e
    _locate_filter_refusal(e, label, type_label; subject = "field")
  end
end
@noinline function _array_literal_at(f::Models.ArrayFormatter, @nospecialize(values))
  values isa Vector{Int64} && return f(values)
  values isa Vector{String} && return f(values)
  values isa Vector{Float64} && return f(values)
  values isa Vector{Any} && return f(values)
  return _array_literal_other(f, values)
end
@noinline _array_literal_other(f::Models.ArrayFormatter, @nospecialize(values)) = f(values)

# #31: render the `@search` lookup — `to_tsvector(<config>, col) @@ <tsquery>` — on a text column: a
# bare one, or one reached through a ForeignKey or a CTE (read after `column` renders, as the array
# lookups are). The value is the search text, parsed as a plain `SearchQuery` with no config as in
# Django, or a `SearchQuery`, whose config the column is parsed with too.
#
# #1021: a `SearchVectorField` column is already a document, so it is searched as it is — `col @@
# query`, no `to_tsvector` — and the query's config applies to the query alone. That is the branch on
# `field.type` below. A config that differs from the one the column was filled with is the caller's to
# match, as in Django: the stored document does not say which it was built with.
#
# #1599 group 3: the configuration is read from the query's keyword dictionary, untyped, so the call to
# `Dialect.ts_vector_sql` was a dynamic one. At a `String` or `nothing` it is static over the engine
# union; any other value makes the call it made before, behind `@noinline`.
function _ts_vector_sql_at(column::String, @nospecialize(config), @nospecialize(conn::ConnType))
  config isa String && return Dialect.ts_vector_sql(column, config, conn)
  config === nothing && return Dialect.ts_vector_sql(column, nothing, conn)
  return _ts_vector_sql_open(column, config, conn)
end
@noinline _ts_vector_sql_open(column::String, @nospecialize(config), @nospecialize(conn)) =
  Dialect.ts_vector_sql(column, config, conn)

function _render_search_operator(v::SQLTypeOper, column::String, instruc::SQLInstruction)::String
  Dialect._supports_at(instruc.connection, :full_text_search) || throw(Dialect.fts_capability_error(instruc.connection, "The @search lookup"))
  field, _ = _operand_field(v, instruc)
  (field !== nothing && field.type in ("VARCHAR", "TEXT", "TSVECTOR")) ||
    throw(FilterError("The \e[31m@search\e[0m lookup searches a text column (a CharField or " *
                      "TextField) or a SearchVectorField, and \e[31m$(_array_lookup_label(v))\e[0m is " *
                      "not one. To search several columns, or an expression, project a SearchVector and " *
                      "search its name: \e[4m\e[32mvalues(\"doc\" => SearchVector(…)).filter(\"doc__@search\" => …)\e[0m (#1021)."))
  # The parse ladder admits only these two (`_check_fixed_shape_lookup`); this is the fail-safe for a
  # spelling that bypasses it.
  # The text, or a `SearchQuery(…)` node, read through the slot's accessors (#1599 round 10).
  values = _oper_literal(v)
  operand = values isa AbstractString ? SearchQuery(values) : _oper_value_node(v)
  _is_fts_node(operand, "SEARCH_QUERY") ||
    throw(FilterError("The \e[31m@search\e[0m lookup takes the search text or a SearchQuery(...) (#31)."))
  query = operand::FObject
  vector = field.type == "TSVECTOR" ? column : _ts_vector_sql_at(column, query.kwargs["config"], instruc.connection)
  rendered = _on_join_right(() -> _render_fts_operand(query, instruc), instruc)
  return Dialect.search(instruc.connection, vector, rendered)
end

# The path an array lookup names, for its messages: the field path the caller wrote, or the memo
# key's path for a joined or CTE column. `"this expression"` for an operand with neither (`@len`).
# The `@search` lookup's messages use it too (#31).
function _array_lookup_label(v::SQLTypeOper)::String
  c = _oper_column(v)
  c isa SQLField && c.field isa String && return c.field
  k = c isa Union{SQLField,CTEReference,JoinedReference} ? memo_key(c) : nothing
  return k === nothing ? "this expression" : k[2]
end

# #352: sargable rewrite for `col__@yyyy_mm` / `col__@year` / `col__@date` comparisons.
#
# `to_char(col, 'YYYY-MM') <= $1` (and the EXTRACT(YEAR ...) equivalent) puts a function call on
# the indexed column: no index on `col` applies, and PostgreSQL cannot estimate selectivity
# through it (issue #352 measured a 193x row-count misestimate cascading into an 18+ minute plan).
# Rewritten as a plain comparison/range on the raw column:
#
#   @exact (bare `=`)  col >= F AND col < N
#   @gte               col >= F
#   @gt                col >= N
#   @lte               col < N
#   @lt                col < F
#
# where F = first day of the bucket period and N = first day of the following period. `@date`
# needs no range at all (F == the literal) since to_char at day granularity on a DATE column
# preserves chronological order exactly — the rewrite there is just "drop the to_char".
#
# #373 extended the rewrite to a JOINED path (`fk__col__@yyyy_mm`), which #352 had left out
# because the terminal field's TYPE — what the DATE-only gate below needs — is not readable off
# `instruc.object.model`. See `_resolve_bucket_column` for how that is answered.
#
# Scope:
#   - Only a plain DATE column (`_is_date_field`) — TIMESTAMPTZ/TIMESTAMP are excluded because
#     to_char renders in the session TimeZone, so naively computing F/N would shift the boundary
#     around midnight. Left on the existing rendering.
#   - Only a plain scalar RHS (String/Number) — an F()/subquery/Case RHS falls through unchanged.
#
# Returns the rendered SQL string, or `nothing` to fall through to the existing rendering.
function _render_sargable_date_range(v::SQLTypeOper, instruc::SQLInstruction)::Union{String,Nothing}
  col = _oper_column(v)
  isa(col, SQLTypeField) || return nothing
  fobj = col.field
  isa(fobj, FObject) || return nothing
  raw_field = fobj.column
  # #444: a CTE-scoped bucket column arrives as a handle rather than a `"<cte>__col"` string. It
  # must be admitted here or the rewrite silently stops firing for every CTE date filter — the exact
  # failure mode #376 describes two paragraphs down in `_resolve_bucket_column`, reached by a
  # different route. Measured against main by rendering both spellings: without this line
  # `filter(CTE("ev","seen__@yyyy_mm__@lte") => "1991-10")` degraded from `"seen" < '1991-11-01'`
  # back to `to_char("seen",'YYYY-MM') <= '1991-10'`.
  # #481: `JoinedReference` for the same reason, one namespace over.
  isa(raw_field, Union{String,CTEReference,JoinedReference}) || return nothing
  v.operator in ("=", ">=", ">", "<=", "<") || return nothing
  values = _oper_literal(v)
  (values isa AbstractString || values isa Number) || return nothing

  # The bucket gate runs BEFORE the column is resolved: resolving a joined path renders its join,
  # and a non-bucket transform (`@month`, `@quarter`, …) must never reach that.
  bucket = if fobj.function_name == "EXTRACT_DATE" && _kwarg_is(fobj.kwargs, "format", "YYYY-MM")
    :yyyy_mm
  elseif fobj.function_name == "DATE"
    # #562: `@date` used to be a `ToChar(x, "YYYY-MM-DD")`, i.e. an `EXTRACT_DATE` node carrying the
    # mask. It is now a named `DATE` function so the dialect can pick the per-engine spelling. This
    # arm moves with it, and it is load-bearing in a way no correctness test can see: on a plain
    # `DateField` the rewrite DROPS the transform entirely, so a stale marker here does not render
    # wrong SQL — it silently stops rewriting, the #376 failure mode.
    :date
  elseif fobj.function_name == "EXTRACT" && _kwarg_is(fobj.kwargs, "part", "YEAR")
    :year
  else
    return nothing
  end

  f_meta_any, column_sql = _resolve_bucket_column(raw_field, instruc)
  f_meta_any === nothing && return nothing
  # #1599 layer 5: a field of the closed set (the model's fields, or the memo's `memo_field`), which the tuple the
  # resolvers return widened to `Any`; asserted, so `bind` captures a typed local and reads its slots statically.
  f_meta = f_meta_any::Models.AnyField
  _is_date_field(f_meta) || return nothing                          # DATE only, not TIMESTAMP(TZ)

  # #576: this rewrite runs AHEAD of every branch in `_get_filter_query`, so for `@date` / `@yyyy_mm`
  # / `@year` on a plain `DateField` it — not the transform ladder — is what formats the user's
  # value, and it was the leak nobody had named. `raw_field` is the spelling the user wrote (a
  # String, or a `CTEReference`/`JoinedReference` that prints as one) and `f_meta` is the terminal
  # field, so both message labels are real here rather than synthesised.
  # #1599 layer 5: a function, not a local closure: the closure captured `raw_field`'s three-member union, so its type was
  # built at run time and each call to it dispatched (`_bucket_bind`).

  if bucket == :date
    # Same granularity as the column: no range, operator unchanged — just drop the to_char.
    # This `bind` is the only one handed the RAW value; the range arms below bind computed `Date`s.
    return string(column_sql, " ", v.operator, " ", _bucket_bind(instruc, f_meta, raw_field, values))
  end

  # Both helpers refuse a value with an `InvalidValueError` carrying the reason alone — their own
  # checks since #988, and `Models.format_yyyy_mm`'s on a bad shape — and neither has a field to
  # name, so the location is attached here.
  #
  # #1088/#1091: only `=` holds the year to 1–9999. A comparison's year is a bound, so one no date can
  # express (`"date__@year__@gte" => 99999`) is not refused: the bounds answer `nothing`, and the
  # filter falls through to the plain extracted comparison, which every engine answers naturally (no
  # rows, or every row) — a `Date` bound of year 99999 is one SQLite cannot compare and PostgreSQL may
  # not parse. The value's shape is checked either way.
  bounds = try
    ranged = v.operator == "="
    bucket == :yyyy_mm ? _bucket_bounds_at(_yyyy_mm_bucket_bounds, values, ranged) :
                         _bucket_bounds_at(_year_bucket_bounds, values, ranged)
  catch e
    _locate_filter_refusal(e, raw_field, f_meta.type)
  end
  bounds === nothing && return nothing
  first_of_period, next_period = bounds

  if v.operator == ">="
    return string(column_sql, " >= ", _bucket_bind(instruc, f_meta, raw_field, first_of_period))
  elseif v.operator == ">"
    return string(column_sql, " >= ", _bucket_bind(instruc, f_meta, raw_field, next_period))
  elseif v.operator == "<="
    return string(column_sql, " < ", _bucket_bind(instruc, f_meta, raw_field, next_period))
  elseif v.operator == "<"
    return string(column_sql, " < ", _bucket_bind(instruc, f_meta, raw_field, first_of_period))
  else # "="
    p1, p2 = _bucket_bind(instruc, f_meta, raw_field, first_of_period), _bucket_bind(instruc, f_meta, raw_field, next_period)
    return string("(", column_sql, " >= ", p1, " AND ", column_sql, " < ", p2, ")")
  end
end

# A date-bucket value bound through the field's own formatter, guarded as every filter value is (#576).
_bucket_bind(instruc::SQLInstruction, @nospecialize(f_meta::Models.AnyField), @nospecialize(raw_field), @nospecialize(x)) =
  _add_parameter_at(instruc, _guarded_format(f_meta.formatter, x, "=", raw_field, f_meta.type))

# `add_parameter!(instruc, v)` for a formatted value, untyped, at its concrete type (#1599 layer 5): one arm per type a
# date-bucket bind formats to, and an array lookup's literal, each the same call; any other value takes it behind `@noinline`. Over the untyped value
# the call dispatched at run time (the sargable rewrite of `"date__@year" => 2008`).
@noinline function _add_parameter_at(instruc::SQLInstruction, @nospecialize(v))
  v isa String && return add_parameter!(instruc, v)
  v isa Int64 && return add_parameter!(instruc, v)
  v isa Dates.Date && return add_parameter!(instruc, v)
  v isa PormGArrayLiteral && return add_parameter!(instruc, v)   # an array lookup's list, and its refusal off PostgreSQL (#1844)
  return _add_parameter_other(instruc, v)
end
@noinline _add_parameter_other(instruc::SQLInstruction, @nospecialize(v)) = add_parameter!(instruc, v)

# The same with the parameter's SQL type (`add_parameter!(instruc, v; sql_type)`): a JSON document's text, a list of
# keys, a network's text (#1599 layer 5).
@noinline function _add_parameter_at(instruc::SQLInstruction, @nospecialize(v), sql_type::String)
  v isa String && return add_parameter!(instruc, v; sql_type = sql_type)
  v isa Vector{String} && return add_parameter!(instruc, v; sql_type = sql_type)
  return _add_parameter_other(instruc, v, sql_type)
end
@noinline _add_parameter_other(instruc::SQLInstruction, @nospecialize(v), sql_type::String) =
  add_parameter!(instruc, v; sql_type = sql_type)

# `f(value; ranged)` for a bucket's bounds (`_year_bucket_bounds`, `_yyyy_mm_bucket_bounds`) with the value read untyped
# from the filter (#1599 layer 5): an integer year and a `"YYYY-MM"` label at their types; anything else at run time.
@noinline function _bucket_bounds_at(f::F, @nospecialize(value), ranged::Bool) where {F<:Function}
  value isa Int64 && return f(value; ranged = ranged)
  value isa String && return f(value; ranged = ranged)
  return _bucket_bounds_other(f, value, ranged)
end
@noinline _bucket_bounds_other(f::F, @nospecialize(value), ranged::Bool) where {F<:Function} = f(value; ranged = ranged)

# Terminal field metadata + rendered SQL for the column a date-bucket comparison targets, or
# `(nothing, "")` to fall through to the existing rendering.
#
# A bare column reads its metadata straight off the queried model. A JOINED path (#373) cannot:
# `FObject.column` still holds the unsplit dotted string at this point, and the terminal field only
# becomes knowable once the path has actually been walked. So the path is RENDERED first and the
# type read back out of `tab_field_cache`, which `_build_row_join` populates as it goes.
#
# Rendering first is the design, not a compromise. `_build_row_join` is the only authority on which
# model and field a dotted path resolves to — forward FK, reverse relation, many-to-many, and the
# `driver` → `driver_id` short-form rewrite whose ambiguity against a declared `related_name` is
# documented on `_resolve_fk_short_form`. Re-deriving that walk here would be a SECOND resolver able
# to disagree with the renderer, and a disagreement puts the date range on a different table's
# column with no error and wrong rows. Nothing is saved by not rendering, either: the rewritten
# predicate references the joined column, so the join is built either way.
#
# The early render is side-effect-free in every way that matters here: `build_joins.jl` binds no
# parameters, and `_insert_join` dedups on (a, b, key_a, key_b, alias_a) — so when the DATE gate
# rejects the field, the fall-through renders the same path again and gets the same alias back.
# Identical SQL, one extra traversal.
function _resolve_bucket_column(raw_field::String, instruc::SQLInstruction)
  if !contains(raw_field, "__")
    f_meta = get(instruc.object.model.fields, raw_field, nothing)
    f_meta === nothing && return (nothing, "")
    return _checked_bucket_column(f_meta, raw_field, _get_select_query(raw_field, instruc), instruc)
  end

  # A CTE-rooted reference now takes the `::CTEReference` method below (#444) rather than this
  # branch, but the reasoning that makes the DATE gate trustworthy over a CTE is the same and is
  # recorded here because it is not obvious.
  # A CTE model's column types are INFERRED (`_set_field_from_sql_function`, ctes.jl), so the
  # question is whether one can ever be typed DATE while the column holds something else. It cannot:
  # a plain-column projection reads the real field; COUNT/SUM yield IntegerField; CASE/WHEN route
  # through `_case_output_field`, which types a CASE as DATE only when every non-NULL branch is
  # itself a date column (#812) or `output_field` names `date`, which the SQL casts to a date on
  # both engines (`date(…)` on SQLite since #822, and for `Coalesce` & co. since #852);
  # MIN/MAX carry the base DateField and genuinely produce a date; and every OTHER function —
  # `ToChar` included, which is what would actually produce a "1991-10" text column — is rejected
  # outright when the CTE model is built unless it declares its type. So the DATE gate is as
  # trustworthy here as anywhere else.
  #
  # #376: the drift guard below still MATCHES on a CTE path. It matched before the fix too — both
  # sides read the SAME field object, so they agreed on the physical name and the rewrite was
  # applied to a column the CTE does not expose. What changed is WHICH name they agree on: the CTE
  # model's fields now carry no db_column (`Models.field_without_db_column`, applied in
  # `_build_cte_custom_model`), so `field_db_column(f_meta, <alias>)` and the rendered column both
  # answer the projection ALIAS. Resolving the alias at the REFERENCE site instead would have left
  # `f_meta` claiming the physical name while the render answered the alias — failing this guard
  # closed and silently dropping the #352/#373 rewrite for every CTE date-bucket filter, with no
  # other symptom. That is why the fix belongs at construction.
  column_sql = _get_select_query(raw_field, instruc)
  # #474: a String path reaching HERE is base-model. #492 restored `"<cte>__<col>"`, so that is no
  # longer true by construction — it is true because `_resolve_cte_string_paths` (`ctes.jl`) has
  # already rewritten every CTE-rooted string into a `CTEReference` by the time `build()` renders
  # anything. Rewriting rather than gating is exactly what keeps this line correct: had the string
  # stayed a string and been resolved here, it would read `:base` while the join builder wrote
  # `:cte`, silently dropping the #352/#373 rewrite on one spelling only. Its CTE twin below asks
  # for the same entry under the other half of the namespace.
  f_meta = memo_field(instruc, memo_key(:base, raw_field))
  f_meta === nothing && return (nothing, "")
  return _checked_bucket_column(f_meta, String(last(split(raw_field, "__"))), column_sql, instruc)
end

# #444 — the CTE-handle twin of the joined-path branch above, and deliberately identical to it in
# every step: render first (only `_build_row_join` is authority on what a path resolves to), read
# the terminal field back out of `tab_field_cache`, then run the same drift guard. The cache key is
# `_cte_as(ref)` — `"<name>__<path>"` — which is precisely the key `_build_row_join` writes, because
# the segment vector it walks is the one the pre-#444 string produced. All the reasoning above about
# why the DATE gate can be trusted over a CTE (inferred column types, #376's db_column stripping)
# applies here unchanged.
function _resolve_bucket_column(ref::CTEReference, instruc::SQLInstruction)
  column_sql = _get_select_query(ref, instruc)
  f_meta = memo_field(instruc, memo_key(ref))   # #474: namespaced memo
  f_meta === nothing && return (nothing, "")
  return _checked_bucket_column(f_meta, String(last(split(ref.path, "__"))), column_sql, instruc)
end

# #481 — the joined-copy twin. `_resolve_joined` writes the memo entry as it renders, so the read
# below always hits; the same drift guard then applies.
function _resolve_bucket_column(ref::JoinedReference, instruc::SQLInstruction)
  column_sql = _get_select_query(ref, instruc)
  f_meta = memo_field(instruc, memo_key(ref))
  f_meta === nothing && return (nothing, "")
  return _checked_bucket_column(f_meta, ref.path, column_sql, instruc)
end

# Drift guard: the rewrite may only range on a column that IS the one `f_meta` describes. That holds
# by construction on every branch today — `_build_row_join` renders the terminal column through
# `_solve_field` and caches `last_field` from the same model and segment — which is precisely why it
# is worth pinning. If the correspondence ever breaks, the rewrite falls back to the existing
# (correct, merely non-sargable) rendering instead of quietly ranging on some other column.
# Fail-safe, never fail-loud: a mismatch is a PormG-internal invariant, not a user error.
function _checked_bucket_column(f_meta, last_segment::String, column_sql::String, instruc::SQLInstruction)
  expected = safe_column_identifier(Models.field_db_column(f_meta, last_segment), instruc.connection)
  endswith(column_sql, string(".", expected)) || return (nothing, "")
  return (f_meta, column_sql)
end

# Reuses Models.format_yyyy_mm for shape/type validation (String "YYYY-MM" regex, or 6-digit
# Integer YYYYMM), then parses the normalized string for range math. Since #1091 format_yyyy_mm also
# refuses a month outside 01-12, on every path — this rewrite used to be the only place that did,
# by catching `Dates.Date(y, m, 1)`'s `ArgumentError`.
#
# #988: every refusal in these three helpers is an `InvalidValueError`, because the value they check
# is bound. They used to raise `FilterError`, which made `"date" => "2026-13-45"` and
# `"date__@yyyy_mm" => "1991-13"` two error types for one failure: a bad value. `FilterError` is for
# what shapes the SQL — a lookup, an operator — and none of these does.
# A year outside 1..9999 cannot be expressed as a date bound: `Dates.Date` happily accepts year 0
# and negatives and stringifies them as "0000-01-01" / "-0005-01-01", which both backends reject at
# execution with an opaque server-side error — and `format_date_sql(::Date)` is a bare `string(...)`
# that validates nothing. Takes any `Real` so it can run before `Int(...)` narrowing.
#
# #1088: the bound is the RANGE half, so it answers rather than throws — the caller decides. `=` refuses
# a year outside it (`_year_out_of_bound`), and a comparison falls back to the extracted year instead.
_year_in_bound(y::Real) = 1 <= y <= 9999
_year_out_of_bound() =
  InvalidValueError("The year is out of the range a date bound can express (1-9999)", :range)

# The `[first, next)` dates of a `YYYY-MM` bucket, or `nothing` for a comparison (`ranged = false`)
# whose year no date can express. `Models.format_yyyy_mm` checks the shape and the calendar month
# under every operator (#1091), and the year `0000` for an exact value.
function _yyyy_mm_bucket_bounds(value; ranged::Bool = true)::Union{Nothing,Tuple{Dates.Date,Dates.Date}}
  normalized = Models.format_yyyy_mm(value; ranged = ranged)   # throws InvalidValueError on a bad value
  y = parse(Int, normalized[1:4])
  m = parse(Int, normalized[6:7])
  # The regex admits "0000-01", which would render the unusable "0000-01-01". Same bound as @year.
  _year_in_bound(y) || (ranged ? throw(_year_out_of_bound()) : return nothing)
  first_of_period = Dates.Date(y, m, 1)
  return first_of_period, first_of_period + Dates.Month(1)
end

# Resolve `@year`'s RHS to a calendar year, accepting every value shape the pre-#352 rendering
# accepted via `Models.format_number_sql` — Integer, Decimal, and a whole-valued Float (an ETL
# app pulling a year out of a Float64 DataFrame column is the common case), plus a numeric
# String. Narrowing this would be a breaking change for callers, not a tightening.
#
# What IS rejected, under every operator, because it is no year at all:
#   - Bool (`Bool <: Integer` in Julia; format_number_sql carries a ::Bool overload for exactly
#     this trap) — `false` would silently become year 0.
#   - a fractional year (1991.7) — `:format` since #1088, as `Models.format_year_sql` reports it.
# And for `=` only, the range (#1088): a year outside 1..9999 — `Dates.Date` accepts year 0 and
# negatives and renders them "0000-01-01" / "-0005-01-01", which both backends reject at execution
# with an opaque server-side error; `format_date_sql(::Date)` is a bare `string(...)` and validates
# nothing. For a comparison such a year is a bound, so this answers `nothing` and the caller renders
# the extracted year instead.
# The string branch parses base-10 explicitly: `tryparse(Int, "0x10")` returns 16 in Julia, so
# the default would silently accept a hex literal as a year.
function _year_bucket_bounds(value; ranged::Bool = true)::Union{Nothing,Tuple{Dates.Date,Dates.Date}}
  # The range check runs BEFORE `Int(...)` narrowing on every numeric branch: `Int(big(10)^20)`
  # and `Int(1e30)` throw a raw `InexactError`, which is not a PormGError at all and whose message
  # never mentions a year filter. `isinteger(1e30)` is `true`, so the whole-year guard alone does
  # not stop it. Comparing first works on any Real — BigInt, BigFloat, Rational, Decimal.
  y = if value isa Bool
    throw(InvalidValueError("A __@year filter requires a year, not a Bool", :type))
  elseif value isa Integer
    value
  elseif value isa Decimals.Decimal
    # Ahead of the `Real` arm (#1120): Base's `isinteger` calls a `Decimal` fraction such as
    # `2024.0000000000000000000000001` whole, and `Int(::Decimal)` raises for a whole `2024.0`.
    n = Models._decimal_integer(value)
    n === nothing && throw(InvalidValueError("The value is not a whole year for a __@year filter", :format))
    n
  elseif value isa Real
    isinteger(value) || throw(InvalidValueError("The value is not a whole year for a __@year filter", :format))
    value
  elseif value isa AbstractString
    # A digit string too long for `Int` is a whole year out of range, not malformed — as it is on the
    # transform path (`Models.format_year_sql`), so both report it as `:range` (#1091 review).
    n = something(tryparse(Int, strip(value), base=10), tryparse(BigInt, strip(value), base=10), Some(nothing))
    n === nothing && throw(InvalidValueError("The value is not a valid year for a __@year filter", :format))
    n
  else
    throw(InvalidValueError("A __@year filter requires a year as an Integer, a whole Real, or a numeric String; got a $(typeof(value))", :type))
  end
  _year_in_bound(y) || (ranged ? throw(_year_out_of_bound()) : return nothing)
  first_of_period = Dates.Date(Int(y), 1, 1)
  return first_of_period, first_of_period + Dates.Year(1)
end
