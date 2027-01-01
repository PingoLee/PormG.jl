# Rendering the SELECT list and ORDER BY (#130): `get_select_query`, the projection kinds and
# output names it records, and `get_order_query` with its NULLS placement. `build` (in
# `build_query.jl`) calls both; the types a projection renders are `projection_types.jl`'s.

# #441: the name a projection is RENDERED under. `custom_as` holds it for an aliased field path
# (`"s" => "parent__sku"`); `_as` holds it for everything else. Same expression `_query_select` and
# `get_order_query` use to decide a slot's alias, so the three agree by construction.
_projection_output_name(v::SQLTypeField) = v.custom_as !== nothing ? v.custom_as : v._as
_projection_output_name(v::SQLTypeText) = v.custom_as !== nothing ? v.custom_as : v._as

# #1698 phase 2 (round 6, row 27): the two calls on an `SQLField.field` value, as positional functions for
# `with_field_part`. Each splits on `nothing` rather than pass a `Union` value as a keyword, which would
# make the keyword `NamedTuple` abstract and the call dynamic again (#1711); `nothing` is each keyword's
# default, so both arms mean what the one keyword call meant.
_select_field_part(part, instruc::SQLInstruction, _as::Union{Nothing,String}) =
  _as === nothing ? _get_select_query(part, instruc) : _get_select_query(part, instruc; _as = _as)
_read_kind_field_part(part, instruc::SQLInstruction, rendered) =
  rendered === nothing ? _read_kind(part, instruc) : _read_kind(part, instruc; rendered = rendered)
# An ORDER BY term's render under its scope, with the term at its concrete type: the walk runs BEFORE the
# closure is built, so the closure captures a concrete value. A closure capturing the `FieldPart` itself
# has its type built at run time, and the scope call on it stays dynamic (review of #1698 phase 2).
_order_term_select(part, instruc::SQLInstruction, group_key::Bool) =
  _with_render_scope(() -> _select_field_part(part, instruc, nothing), instruc; group_key = group_key)
# A barrier, so the walk's ten arms are not inlined into `get_order_query`: inlined, they grew its body
# and the build allocated more on every query, ordered or not (`alloc_baseline.jl`).
@noinline _render_order_term(@nospecialize(order_node), instruc::SQLInstruction, group_key::Bool) =
  with_field_part(_order_term_select, order_node, instruc, group_key)

# #564 — the SELECT-`*` half of the projection-kind map.
#
# `get_select_query` records a kind per PROJECTION, so a query whose result carries columns it never
# projected — `SELECT "Tb".*` — records none for them, and the read path would stop coercing columns
# it coerced before. This fills that case from the model.
#
# A static scan from the model is sound here because a star emits the PRIMARY MODEL's own columns and
# nothing else: `query()` refuses an un-projected joined query outright ("Joined queries must
# explicitly select fields using .values(...)"), and the explicit `values("*", "joined__field")`
# spelling still expands the star over the base table alone, with the joined column arriving as its
# own projection (which `get_select_query` has already typed).
#
# Keyed under BOTH the field name and its `db_column`, because `SELECT "Tb".*` returns PHYSICAL
# column names: the predecessor of this code keyed only on the field name, so a
# `DateTimeField(db_column = "created")` was silently never coerced. A key the row does not carry
# costs nothing — the read loop only visits keys the row has.
# #965 — the kind a model FIELD's values are READ as: the read view (`_read_kind`) of the field's own
# kind, so a column reads the same in a wildcard as it does projected. A boolean reads as `CBool`:
# SQLite stores it as 0/1 and its driver hands back the integer, while PostgreSQL's hands back a `Bool`,
# and `value_parser(::CBool, ::PormGSQLite)` turns the one into the other.
_field_read_kind(f::PormGField)::Union{CanonicalType,Nothing} = _stored_read_view(_field_kind(f))

# Returns whether the projection has a wildcard over a model where a field's column has another name, which `build()` then
# writes out (`_name_wildcard_columns!`). Asked here because this loop already reads every field's column.
function _record_wildcard_projection_kinds!(instruc::SQLInstruction)::Bool
  # An EXPLICIT `"*"` counts too, not only an empty projection list. `values("*")` and
  # `values("*", "team__founded")` both put every model column in the result under its own name, and
  # the second spelling is the one PormG's own error message recommends for a joined query ("Tip: Use
  # .values(\"*\", \"joined_model__field_name\")"). Recording only the empty case left that spelling
  # returning a MIX — the joined alias typed, the wildcard columns raw — in one row.
  isempty(instruc.object.values) || any(_is_wildcard_projection, instruc.object.values) || return false
  # Every output name an EXPLICIT projection already owns — whether or not it recorded a kind. This
  # runs AFTER `get_select_query`. An alias equal to a field's name is refused where it is declared
  # (`_reject_duplicate_projection_names`), and a query assembled by hand did not pass there: the explicit projection is the
  # more specific answer and wins, and the model-derived kinds are only the fallback for names nothing else claimed.
  #
  # Kinded or not (#648). Guarding only against CLOBBERING a recorded kind (a `get!`) left an
  # untyped alias exposed: `values("*", "price" => Count("id"))`, with `price` a
  # `DecimalField(db_column = "price_eur")`, recorded nothing for `:price`, so the star claimed it as
  # `CDecimal` and SQLite turned the count into a `Decimal`. The temporal parsers never showed this —
  # they hand a number straight back — but the decimal parser converts one.
  claimed = Set{Symbol}()
  for i in eachindex(instruc.select)
    isassigned(instruc.select, i) || continue   # sized to `values`, filled in order (#1335)
    v = instruc.select[i]
    _is_wildcard_projection(v) && continue
    name = _projection_output_name(v)
    name === nothing || push!(claimed, Symbol(name))
  end
  renamed = false
  for (fname, fmeta) in instruc.object.model.fields
    renamed |= Models.field_db_column(fmeta, fname) != fname
    kind = _field_read_kind(fmeta)
    kind === nothing && continue
    key = Symbol(fname)   # the row's key, whatever the column is called (#2080)
    key in claimed || get!(instruc.projection_kinds, key, kind)
  end
  return renamed
end

# #1099: what one `values()` entry adds to GROUP BY — the rule stated once. `get_select_query` asks it
# as it builds, and `_degenerate_aggregate` asks it before the build, so the two cannot drift: a rule
# restated at a second site type-checks, and stays right only until the first site changes (#474).
# - `:none` — a `Value(...)` literal, or a projected `Subquery`/`Exists` (#92): no term;
# - `:aggregate` — a resolved aggregate (#722): no term, and the statement aggregates;
# - `:window` — a window that is not also an aggregate (#756): no term here, but its OVER terms can be
#   grouped later (`_group_window_terms!`);
# - `:group` — anything else: a column, a path, a handle, a row expression. It adds a positional term.
# Whether the STATEMENT aggregates is a separate question (#776): a window over an aggregate does,
# and `get_select_query` reads `_contains_agg` beside this for it.
function _group_role(v::ProjectionNode, instruc::SQLInstruction)::Symbol
  v isa SQLTypeText && return :none
  node = v.field
  node isa Union{SubqueryObject,ExistsObject} && return :none
  node isa Union{SQLTypeFunction,SQLTypeF} || return :group
  _with_field_part_open(_resolved_agg, node, instruc) && return :aggregate   # #1599: at the member's type
  _with_field_part_open(_resolved_window, node, instruc) && return :window
  return :group
end

# #1612 — the node `get_select_query` renders into. The render writes the resolved SQL into the node's
# `field` and stores it in `instruc.select`, so a projection the caller's handler holds is copied first
# (#43, #1624: the build writes nothing into the handler). The copy is one level, as
# `Base.deepcopy(::SQLTypeField)` has always been, and is spelled per concrete type: `deepcopy` on the
# vector's abstract element type was a dynamic call with a run-time walk behind it, which a trimmed build
# has no compiled target for (`juliac --trim`, the verifier reached it from `list(T)`). An `SQLText` (a
# `Value(x)` literal) is immutable and is only read, so it is its own copy. The element is a
# `ProjectionNode` (#1698), so these two arms are the whole set.
function _projection_copy(v::ProjectionNode)
  v isa SQLText && return v
  return _field_copy(v::SQLField)
end
# One method, so a call on an abstract `SQLTypeField` value is still static (`SQLOrder.field` is `SQLField` since
# #1599 slice C). Narrowed
# to `SQLField`, the one `SQLTypeField` in src/, `deepcopy` is the one-level `Base.deepcopy(::SQLTypeField)`
# in types.jl, called statically (and the slots the memo keys read stay that method's to copy, #1004).
function _field_copy(v::SQLTypeField)
  v isa SQLField && return deepcopy(v)::SQLField
  return deepcopy(v)
end

"""
  get_select_query(values::Vector{ProjectionNode}, instruc::SQLInstruction)

  Iterates over the values of the object and generates the SELECT query for the given SQLInstruction object.

  #### ALERT
  - This internal function is called by the `build` function.

  #### Arguments
  - `object::SQLObject`: The object containing the values to be selected.
  - `instruc::SQLInstruction`: The SQLInstruction object to which the SELECT query will be added.
"""
function get_select_query(values::Vector{ProjectionNode}, instruc::SQLInstruction)
  _guard_select_condition_collision(values, instruc)   # #706
  # #1335: one slot per projection, so `select[i]` is `values[i]`'s. It was a fixed 60-slot buffer and
  # the 61st projection threw `BoundsError`. Slots past `i` stay `undef` until the loop reaches them,
  # which the readers called mid-build already guard with `isassigned`.
  resize!(instruc.select, length(values))
  for i in eachindex(values) # linear indexing
    v_copy = _projection_copy(values[i])
    mark = parameter_mark(instruc)   # #1130: what this projection binds, for `projection_params`

    # SQLText (from Value(x)) is a literal value, not a column reference.
    # Handle it separately: parameterize via _get_select_query(::SQLText) 
    # and use custom_as as the alias.
    if isa(v_copy, SQLTypeText)
      resolved = _get_select_query(v_copy, instruc)
      # Wrap into an SQLField for consistent SELECT rendering
      alias = v_copy.custom_as !== nothing ? v_copy.custom_as : v_copy._as
      instruc.select[i] = SQLField(resolved, alias)
      if alias !== nothing
        # #474: a `Value(x)` literal is never CTE-rooted — `Value(CTE(...))` is refused (#444).
        memo_projection!(instruc, memo_key(:base, alias), instruc.select[i])
        # #721: SQLite binds a date or time literal as its stored text, so it comes back as text;
        # record the literal's kind and the #564 read path parses it back into a typed value. That
        # is the type that went in for `Date`/`Time`; a naive `DateTime` comes back as a UTC
        # `ZonedDateTime`, exactly as a SQLite `DateTimeField` column reads (the canonical text
        # carries `+00:00`) — the column's behavior, not a new one. `nothing` for every non-temporal
        # literal. On PostgreSQL the kind is inert: every `value_parser` there is `nothing`.
        # #1122: a `Bool` literal reads as `CBool`, as `_field_read_kind` types a boolean column
        # (#965) — SQLite binds it as 0/1 and hands the integer back. In the read view
        # (`_literal_read_kind`) and not in `literal_canonical_kind`, which also feeds the binders
        # (#882's reason). A `Subquery` over it inherits the kind through the inner build's record.
        kind = _read_kind(v_copy, instruc)
        kind === nothing || _store_projection_kind!(instruc, Symbol(alias), kind)
        _projection_params!(instruc)[alias] = bound_since(mark)
      end
      continue
    end

    # #1099: GROUP BY comes from `_group_role`, which `_degenerate_aggregate` asks before the build.
    # Its arms record why each kind is or is not a term:
    # - #722: an aggregate is resolved, not read off the node — a condition that names an aggregate
    #   (or window) alias makes the projection one too, and its own flag cannot see that. See
    #   `_reads_alias`.
    # - #756 review: "aggregate" and "window" are independent questions. A projection can be BOTH —
    #   `Rank(…) + Sum(…)`, or a `Case` with an aggregate in one branch and a window in another — and it
    #   is still an aggregate, so the statement needs GROUP BY for its plain columns. Answering
    #   "window" first used to skip the flag and drop the GROUP BY altogether.
    # - #92: a projected scalar subquery / EXISTS is a per-row expression — neither a groupable column
    #   nor an outer aggregate. Pushed into GROUP BY, a mixed projection with a real aggregate emitted
    #   the subquery's positional index there.
    role = _group_role(v_copy, instruc)
    role === :group && push!(instruc.group, i |> string)
    # #776: and "is an aggregate" is not the question the STATEMENT asks. A window over one —
    # `Lag(Sum(…))`, `PARTITION BY Sum(…)` — is a window, so it stays out of GROUP BY, yet it makes the
    # statement aggregate. Keyed on `_is_agg` alone the flag stayed unset, the plain columns beside it
    # were never grouped, and SQLite returned one arbitrary row. See `_contains_agg`. Unlike the
    # questions above, this one needs no `_reads_alias`: it is asked of the STATEMENT, and an alias a
    # condition reads is itself a projection in this same loop, which sets the flag on its own turn.
    (role === :aggregate || (role !== :none && _contains_agg(v_copy.field))) && (instruc.aggregate = true)

    # #441: the memo is keyed on `_as`, which for a field-path projection is the PATH, not the name
    # the column is rendered under (that lives in `custom_as`). So a bare `haskey` hit collapsed
    # projections that share an expression but declare DIFFERENT names — `values("gg" => "note",
    # "hh" => "note")` rendered `as "gg"` twice and dropped `hh` entirely, silently. `_cache_join`
    # (`build_joins.jl`) writes into this same dict keyed by join path, so a projection can also hit
    # an entry that was never a projection at all.
    #
    # Reuse is only correct when the cached entry renders under the SAME output name. Otherwise
    # resolve independently, and leave the memo to whichever entry claimed the key first — the point
    # of the memo is to avoid re-resolving one expression, not to make two projections one.
    # #474: the memo key, not the output name — see `memo_key`. The output-name equality test below
    # is unchanged and still decides REUSE; this only decides which entry is consulted.
    #
    # #706: and only a node the memo can STAND FOR may reuse it — a path, a CTE or joined-copy
    # handle, an outer reference: the gate `_get_filter_query(::SQLTypeField)` applies (#586). A
    # function or `F` projection is keyed by its own alias, so an entry already under that key was
    # written by something else — a `When("points" => …)` condition that rendered the COLUMN — and
    # reusing it replaced `"points" => Sum("points")` with that column, silently. Such a projection
    # always renders its own expression, and then takes that entry over (below): the alias names
    # it, so every later reader — ORDER BY, an alias filter — must find it, not the stray column.
    # `_guard_select_condition_collision` refuses the shape that reached this; the gate is what
    # keeps a projection its own even if a future path writes first.
    cache_key = memo_key(v_copy)
    cached = memo_projection(instruc, cache_key)
    same_name = cached !== nothing &&
                _projection_output_name(cached) == _projection_output_name(v_copy)
    memo_node = v_copy.field isa Union{String,SQLTypeCTE,SQLTypeJoined,OuterRefObject}
    if same_name && memo_node
      instruc.select[i] = cached
      # #979: the entry is not always an earlier PROJECTION's, whose kind is already recorded under
      # this name. A `When("finished" => true, …)` condition in an earlier projection renders the bare
      # column under the same key, and recording nothing here left the column reading raw on SQLite
      # (a 0/1 for a boolean, the stored text for a date). The memo already holds the resolution the
      # kind is read from, so the answer is the one the render branch gives (`_read_kind`, as below).
      kind = with_field_part(_read_kind_field_part, v_copy.field, instruc, nothing)
      kind === nothing || _store_projection_kind!(instruc, Symbol(_projection_output_name(cached)), kind)
    else
      @pormg_debug false
      # #564 — RENDER, AND CARRY OUT WHAT THE RESULT IS.
      #
      # The read path needs the canonical kind of every projection, and the only place that can
      # answer is here: resolving a path is what populates the memos the kind lookup reads, and the
      # rendered form is a bare `String` with nothing left to ask. So the kind is taken from the
      # SAME call that renders, never from a second walk over the node — a second walk is precisely
      # the duplication #564 exists to remove, and it would be free to drift.
      #
      # `FExpression` concretely, not the abstract `SQLTypeF`: `OuterRefObject` is also `<: SQLTypeF`
      # (#533) and has no typed renderer. The kind is the read view of the walk (`_read_kind`, #1034
      # step 3), asked once the node rendered, with the kind the render itself computed where the walk
      # names none yet. `nothing` means "no representation a read parser undoes", and the read path
      # then leaves the column exactly as the driver delivered it.
      # #932: the projection renders in the SELECT list's `:group` phase, under its own output name —
      # what the #194 message calls it. When the outer query groups by this projection's POSITION (the
      # push above, decided before the render), the whole expression is a GROUP BY key, so a correlated
      # subquery inside it is evaluated per input row to form the key and needs no grouped column.
      # Only while the position is TRUE: a `"*"` projection ahead of it expands to the model's columns
      # before the ordinals resolve, so `GROUP BY 3` would name some other column (review of #932).
      # #1711: the closure is named and the call splits on the label, because the label is an
      # `OptionalString` and a `Union` value in a keyword call makes its `NamedTuple` abstract, so the
      # call was fully dynamic: in a trimmed image, a run-time type inference that aborted the typed
      # read. The `nothing` arm passes `label = nothing` explicitly: omitting it would keep the
      # enclosing scope's label, which the #194 message would then name. `local kind`: the closure
      # has its own, so it does not reassign the loop's `kind`, which made that one a `Core.Box`.
      label = _projection_output_name(v_copy)
      group_key = string(i) in instruc.group && !any(_is_wildcard_projection, view(values, 1:i-1))
      render = () -> begin
        original = v_copy.field
        local kind = nothing
        if original isa FExpression
          # #881: one of the renderer's two doors out — an interval it held in milliseconds on SQLite
          # arrives here as the stored text, typed `CInterval`. Date arithmetic is typed by the render,
          # through the rule the walk shares since #1034 step 5b; everything else by the walk: a bare
          # `F("ts__@date")` (#824), a comparison or a bare boolean `F` (#965 — the kind is recorded
          # here, never returned by `_render_expr_typed`, whose kind is the comparison binder's
          # `left_kind`), and arithmetic as the number it means (#1121).
          v_copy.field, rendered = _set_update_query_typed(original, instruc)
          kind = _read_kind(original, instruc; rendered = rendered)
        else
          # #894: `Max`/`Min` over an interval are computed on SQLite milliseconds and leave as the
          # interval text — the second door #881 describes, and typed the way a difference is, on
          # both engines. The kind is taken from the same call that renders, as above; the walk names
          # the same one since #1034 step 5a (`Max(F("start_at") - F("date"))` is an interval to both).
          # #1621: the render's kind itself, so a month it may hold is recorded (`CInterval(true)`).
          interval_kind = nothing
          if _is_fts_node(original, "SEARCH_VECTOR")
            # #1021: a `SearchVector` may be projected under a name — what `"doc__@search"` filters on,
            # Django's annotate-then-filter — and reads as its `tsvector` text. Only HERE, at the top
            # of the SELECT list, past `_check_fts_render`: wrapped, compared or ordered by, it is still
            # refused, because every other site renders it through `_render_function_typed`.
            Dialect._supports_at(instruc.connection, :full_text_search) || throw(Dialect.fts_capability_error(instruc.connection, "SearchVector"))
            # The OUTERMOST query only: a Subquery's single column is a value its parent compares,
            # which is what a SearchVector cannot be.
            instruc.outer === nothing || throw(QueryBuildError(
              "A SearchVector is projected only by the outermost query, where its name can be searched " *
              "with @search. Inside a Subquery it would be a value to compare, which a tsvector is not (#1021)."))
            v_copy.field = _render_fts_operand(original, instruc; _as = memo_name(v_copy))
          elseif original isa FObject
            # #1004: the memo NAME, not the output name. A transform's `_as` (`raceid__year`) spells
            # the related path, and the column render below refreshes the field memo under whatever
            # it is handed — so `_as` filed the FK's own field under the path to the race's `year`.
            sql, interval_ms, interval_kind = _render_function_typed(original, instruc; _as = memo_name(v_copy))
            v_copy.field = interval_ms ? _interval_ms_as_text(sql, instruc.connection) : sql
          else
            v_copy.field = with_field_part(_select_field_part, original, instruc, memo_name(v_copy))   # #1004, as above
          end
          # Render first (above), THEN type — the memo ordering `_render_left_typed` documents. A
          # dotted join key cannot be typed before it has been resolved. A path or a handle reads by the
          # same rule in the reuse branch above (#979); a `Subquery(...)` reads as its one column, which
          # rendering it recorded (#888).
          kind = with_field_part(_read_kind_field_part, original, instruc, interval_kind)
        end
        kind
      end
      kind = label === nothing ? _with_render_scope(render, instruc; label = nothing, group_key) :
                                 _with_render_scope(render, instruc; label, group_key)
      instruc.select[i] = v_copy
      if v_copy._as === nothing
        part_text = _field_part_text(v_copy.field)   # #1599: the text the message printed, at the member's type
        throw(QueryBuildError("Field requires an alias: \e[4m\e[31m$(part_text)\e[0m must have a name using the format \e[4m\e[32m\"field_name\" => $(part_text)\e[0m or use \e[4m\e[32mSQLField($(part_text), \"alias_name\")\e[0m"))
      end
      # `cache_key` is non-`nothing` here: it is `nothing` exactly when `_as` is, which the throw
      # above has already ruled out. Otherwise the first entry stays (#441), with one exception:
      # an entry under this projection's own output name that it was refused (#706). Only that one
      # is taken over — an entry under another name may be `_cache_join`'s, which is not ours.
      (cached === nothing || same_name) && memo_projection!(instruc, cache_key, instruc.select[i])
      # #564: keyed by the RESULT-ROW name, which is what the driver hands back. The reuse branch
      # above records under the same name, by the same rule (#979).
      if kind !== nothing
        name = _projection_output_name(v_copy)
        name === nothing || _store_projection_kind!(instruc, Symbol(name), kind)
      end
    end
    out = _projection_output_name(instruc.select[i])
    out === nothing || (_projection_params!(instruc)[out] = bound_since(mark))
  end

  # #194: the coarse warn that used to sit here is gone — the precise guard is
  # `_check_grouped_correlation`, called at the END of build(). It cannot run here: `get_order_query`
  # still adds to `instruc.group` afterwards, so at this point the group set is incomplete and a
  # legitimate query would be refused. See the guard's own comment.
end

# `order_by(SQLOrder(SQLField(expr)))`: the term has no name to be filed under. It raised a raw `MethodError`.
@noinline _unlabelled_order_error() = throw(QueryBuildError(
  "Invalid order_by() term: an \e[4m\e[31mSQLField\e[0m without a label. Name it, as in " *
  "\e[4m\e[32mSQLOrder(SQLField(F(\"points\"), \"sort_key\"))\e[0m; for a plain column write " *
  "\e[4m\e[32mSQLOrder(\"points\")\e[0m."))

# Resolve NULL placement for one ORDER BY term (#75). The canonical default matches PostgreSQL
# (NULL sorts as the largest value): ASC → :last, DESC → :first — so ordering a nullable column
# returns the same rows on both backends. An explicit SQLOrder(...; nulls=:first|:last) overrides it.
function _nulls_placement(orientation::AbstractString, nulls::Union{Symbol,Nothing})
  nulls === :first && return :first
  nulls === :last  && return :last
  nulls === nothing || _invalid_nulls_placement(nulls)
  return uppercase(strip(String(orientation))) == "DESC" ? :first : :last
end
# The refusal, spelled by `_symbol_text`, not `repr` (#1613): Base shows a `Symbol` through `show_unquoted(::Any)`,
# which a `juliac --trim` build cannot resolve. It was 290 verifier rows once #1599 slice C made the call into
# `_nulls_placement` static; the text is the same (`test_trim_shape_pins.jl` compares the two spellings).
# Imported, not reached as `PormG.ConnectionPool._symbol_text`: `PormG` is a non-constant global here, so the
# qualified spelling was itself a dynamic call.
import PormG.ConnectionPool: _symbol_text
@noinline _invalid_nulls_placement(nulls::Symbol) = throw(QueryBuildError(
  "Invalid nulls placement $(_symbol_text(nulls)); use :first or :last"))  # refusal-value-ok: an order_by keyword argument

# Render one ORDER BY term with explicit NULL placement, portable across backends (#75).
#
# #894: `null_flag`, when given, is a SEPARATE render of the same node as `expr`, for a SQLite interval
# ordered by its re-rendered milliseconds. It binds its own copy of the term's values, identical to
# `expr`'s and in the same order, so the two copies align whichever prints first — the duplication
# the guard below refuses is one text bound once. It is an explicit argument, never compared with
# `expr`: the two texts are equal, and Julia's `===` compares strings by content. Not the projection
# alias: inside an expression SQLite resolves a name to a FROM column first, so
# `values("lap" => F("best") * 2)` would flag the raw `lap` column.
function _order_term_sql(expr, orientation::AbstractString, placement::Symbol, @nospecialize(conn);
                         null_flag::Union{Nothing,AbstractString} = nothing)
  if _emulates_nulls_order(conn)
    # SQLite < 3.30 has no NULLS syntax → emulate placement by sorting on the null-flag first.
    # NULLS FIRST means nulls (flag 1) come first → DESC on the flag; NULLS LAST → ASC on the flag.
    # This references `expr` twice. A resolved ORDER BY column/alias is a bare identifier, but a
    # function-valued order term could render a positional `?` placeholder; duplicating that would
    # bind the value once yet reference it twice → parameter misalignment. Guard against it: only
    # emulate when `expr` is placeholder-free. For the rare parameterized order term on this ancient
    # SQLite, emit the plain term (native NULL placement) — normalization is skipped, never corrupted.
    if null_flag === nothing && occursin('?', string(expr))
      return string(expr, " ", orientation)
    end
    flag_dir = placement === :first ? "DESC" : "ASC"
    return string("(", something(null_flag, expr), " IS NULL) ", flag_dir, ", ", expr, " ", orientation)
  end
  return string(expr, " ", orientation, " ", placement === :first ? "NULLS FIRST" : "NULLS LAST")
end

# `_render_order_terms`' call of `_order_term_sql`, at concrete types (#1599 layer 5). The term is held in the
# `SQLField.field` slot, typed as a union of the node types, and the keyword call built a `NamedTuple` whose
# type was a `UnionAll` (`null_flag` is `nothing` or a `String`), so both calls dispatched at run time, and
# a trimmed image had no code for them (an `order_by` stopped at `_order_term_sql(::String, ::String,
# ::Symbol, ::PostgresConnectionPool)`). By the time it is ordered the term is its rendered text, a
# `String`; the connection is the instruction's slot, a union every member of which `_order_term_sql`'s two
# methods take unspecialized. A `null_flag` of `nothing` is the keyword's default, so the call without it is
# the same call. Each argument that varies is taken unspecialized, so the one compiled body is what every
# call reaches. Anything else takes the same calls through one dynamic arm.
@noinline function _order_term_at(@nospecialize(expr), orientation::String, placement::Symbol,
                                  @nospecialize(conn::Union{Nothing,_SQLEngine}),
                                  @nospecialize(null_flag::Union{Nothing,String}))
  if expr isa String
    null_flag === nothing && return _order_term_sql(expr, orientation, placement, conn)
    return _order_term_sql(expr, orientation, placement, conn; null_flag = null_flag)
  end
  return _order_term_other(expr, orientation, placement, conn, null_flag)
end
@noinline _order_term_other(@nospecialize(expr), orientation::String, placement::Symbol, @nospecialize(conn),
                            null_flag::Union{Nothing,String}) =
  null_flag === nothing ? _order_term_sql(expr, orientation, placement, conn) :
                          _order_term_sql(expr, orientation, placement, conn; null_flag = null_flag)

# #587: the output name under which the expression with memo key `key` is projected, or `nothing`.
# The scan is the one `get_order_query` runs for the same-name case, keyed on the full `memo_key`
# — namespace AND name, never the bare `_as` string: a `Joined("raceid", "year")` projection and a
# base-model `raceid__@year` term share the `_as` text `raceid__year` and differ in both halves —
# the namespace (#474) and, since #1004, the name, whose `@` a transform keeps. For a field-path or
# transform projection the name half is the PATH as written (the chosen name lives in `custom_as`),
# so `values("q" => "date__@yyyy_q")` answers `"q"` for an `order_by("date__@yyyy_q")` term, and
# for nothing spelled `date__yyyy_q`.
function _projected_output_name(instruc::SQLInstruction, key)::Union{Nothing,String}
  key === nothing && return nothing
  for i in eachindex(instruc.select)
    isassigned(instruc.select, i) || continue
    value = instruc.select[i]
    memo_key(value) == key || continue
    return value.custom_as !== nothing ? value.custom_as : value._as
  end
  return nothing
end

# #1004 — is this term a transform (`"raceid__@year"`), whose memo name keeps the `@` its output name
# drops?
_is_transform_term(v::SQLField) = memo_name(v) != v._as

# #1138 — is this term's name a LABEL the caller chose, rather than what the term resolves to? An
# expression reaches `order_by` as `SQLOrder(SQLField(F("grid") + Max("points"), "best"))`, and a path
# can be labelled too (`SQLField("grid", "best")`). ORDER BY never prints the label, so it is no
# evidence of which projection the term means — yet it is the term's memo key: a function projection's
# chosen name is its `_as`, so `(:base, "best")` is the key of every term labelled `"best"`, whatever it
# holds. A path written as itself (`SQLField(f, f)`, every String `order_by`), a `CTE`/`Joined` handle
# and an outer reference are named by what they resolve to, and a transform's memo name is its path, so
# those still match a projection by key.
_is_labelled_term(v::SQLField) = _is_labelled_term(v, v.field)   # #1599: the field read once, so `==` sees a `String`
_is_labelled_term(v::SQLField, @nospecialize(f)) =
  !(f isa Union{SQLTypeCTE,SQLTypeJoined,OuterRefObject}) && !_is_transform_term(v) &&
  !(f isa String && f == v._as)

# #1004 — does `path` walk relations from the query's model to a real column? `"raceid__year"` does
# (the race's `year`); `"date__day"`, a transform's output name, does not. A pure walk: `_build_row_join`
# would answer too, but it APPENDS the join it resolves, and asking must not change the statement.
function _path_names_related_column(q::SQLObject, path::AbstractString)::Bool
  segs = split(path, "__")
  length(segs) > 1 || return false
  model = q.model
  for (i, seg) in enumerate(view(segs, 1:length(segs)-1))
    step = _relation_step(q, model, seg, i == 1)
    step === nothing && return false
    model = step[2]
  end
  return String(segs[end]) in model.field_names
end

function _refuse_order_alias_collision(path::String, projection)
  throw(AmbiguousFieldError(
    "\e[4m\e[31morder_by(\"$(path)\")\e[0m is ambiguous: \e[4m\e[31m$(path)\e[0m is the path to " *
    "a related column and also the name PormG gave the projection " *
    "\e[4m\e[31mvalues($(_projection_spelling(projection)))\e[0m, so the ordering has two meanings " *
    "and PormG will not choose one.\n  " *
    "Write \e[4m\e[32morder_by($(_describe_projection(projection)))\e[0m for the projection, or " *
    "name it — \e[4m\e[32mvalues($(_renamed_projection_spelling(path, projection)))\e[0m — and " *
    "\e[4m\e[32morder_by(\"$(path)\")\e[0m then means the column (#1004)."))
end

# #894 — an ORDER BY term that is a bare `DurationField` column path, on SQLite. Typed after the term
# has been rendered, so the memo the kind lookup reads is populated. #1285: or a CTE column holding a
# duration, which the body left as its text.
# #1599 layer 5: the field read once, so `_is_bare_column` is called at `String` or `CTEReference`.
_bare_string_or_cte(@nospecialize(part)) = part isa Union{String,CTEReference} && _is_bare_column(part)
_orders_as_sqlite_interval(term::SQLField, instruc::SQLInstruction) =
  _interval_as_ms(instruc.connection) && _bare_string_or_cte(term.field) &&
  _with_field_part_open(_expression_kind, term.field, instruc) isa CInterval
_orders_as_sqlite_interval(::Any, ::SQLInstruction) = false

# #1599 slice C: the terms through `with_order_terms`, so each is an `SQLOrder` read statically, or, for a caller's
# own `SQLTypeOrder`, the slot itself through the open arm, which renders it exactly as before.
get_order_query(object::SQLObject, instruc::SQLInstruction) =
  (with_order_terms(_render_order_terms, object, object, instruc); nothing)

# #1599 layer 6: an ORDER BY term's interval form, and its NULL flag, rendered in `scope` with the term at its
# member's type (`_with_field_part_open` hands it over), so the closure each builds has a concrete type.
_interval_operand_scoped(node, instruc, scope::RenderScope) =
  _with_render_scope(() -> _render_interval_operand(node, instruc), instruc, scope)
_interval_ms_flag_scoped(node, instruc, scope::RenderScope) =
  _with_render_scope(() -> first(_render_interval_ms(node, instruc)), instruc, scope)

function _render_order_terms(terms::AbstractVector, object::SQLObject, instruc::SQLInstruction)
  from_columns = nothing   # #1130: the FROM tables' column names, read on the first term that needs them
  for v in terms
    found_in_select = false
    v_field_copy = _field_copy(v.field)   # #1612: one level, per concrete type (see `_projection_copy`)

    # Check if the ORDER BY target matches a selected alias. Only those aliases can be
    # referenced directly in ORDER BY. Cached join paths created while resolving CTE join_field
    # entries must reuse their resolved SQL selector instead of quoting the raw lookup string.
    #
    # Scan `instruc.select` — the RENDERED projections — not `object.values`, the declared ones.
    #
    # #441 changed WHY this matters, and the old reason is worth recording as retired rather than
    # left standing. Before it, `get_select_query` collapsed a projection whose `_as` was already
    # cached onto the cached `SQLField` and discarded its `custom_as`, so a declared name could fail
    # to reach the SQL at all — `values("note", "gg" => "note")` rendered `as "note"` twice and `gg`
    # never appeared. Emitting `ORDER BY "gg"` from the declared list then named neither an output
    # nor an input column: PostgreSQL raises, while SQLite degrades the unresolvable identifier to
    # the literal 'gg' — a constant sort key — and returns the rows UNSORTED with no error.
    #
    # That collapse is gone: the memo is now reused only when the cached entry renders under the
    # SAME output name, so every declared name IS rendered and the two sets agree. Scanning
    # `instruc.select` is still the right choice — it is what the SQL will actually contain, which
    # is the thing `order_by` must resolve against — but it is no longer load-bearing against a
    # silent-wrong-answer bug. Do not "simplify" it back to `object.values` on that basis; the sets
    # agreeing is a property of `get_select_query`, not of this function.
    #
    # `instruc.select` is authoritative and fully populated here: `build` calls `get_select_query`
    # before `get_order_query`, and that is its only writer, assigning contiguously over
    # `eachindex(values)`. The vector is sized up front, so the trailing slots are `undef` — hence
    # the `isassigned` guard. It is the same discipline `_query_select` uses, not the same
    # behavior: that one `return`s at the first gap, this one `continue`s. Equivalent only because
    # assignment is contiguous; `continue` is the safer of the two if that ever stops being true.
    #
    # An ORDER BY term with NO alias cannot name a projection, and must not be compared as if it
    # could: `selected_alias == v_field_copy._as` would reduce to `nothing == nothing` and match
    # every unaliased select entry, which then reaches `quote_identifier(nothing, …)`. Reachable
    # through the fluent surface — a bare `Value("hi")` in `values()` projects with no alias, and
    # `SQLOrder(SQLField(f, nothing))` is accepted by `order_by` — hence the empty-tuple guard.
    #
    # That shape was already broken before #423, raising `MethodError: Cannot convert an object of
    # type Nothing` from the resolution branch — a raw MethodError outside the error taxonomy
    # (#231/#239). Skipping the scan keeps it on exactly that pre-existing path rather than
    # replacing one untyped failure with a different one. The leak is tracked separately.
    #
    # The message has moved twice and the leak has not. #474 made the target type a `MemoKey`; #481
    # widened its namespace half to a `Symbol`; and #478 put the write behind `memo_projection!`,
    # which is typed on `::MemoKey` and so has no method for `nothing` at all. It now reads
    # `MethodError: no method matching memo_projection!(::InstructionObject, ::Nothing, ::SQLField)`
    # — no longer a `convert` error, and raised one frame higher. Same site, same class, same
    # tracked leak; re-quoted so the text does not read as stale.
    #
    # #441 also retired the ambiguity THROW that used to sit inside this loop. It refused
    # `order_by("x")` when `values(...)` projected `x` twice over two different expressions;
    # `values()` now refuses that declaration, so the throw was unreachable and was deleted rather
    # than kept as dead code behind a comment describing an impossible situation. What survives is
    # the loop itself, which answers only "is this name projected at all?" — and since no name can
    # now be projected twice, it could `break` on the first hit; it does not, only because running
    # to completion costs nothing over a projection list.
    #
    # #1138: a LABELLED term skips the scan too. It matched on its label alone, so
    # `values("best" => Max("points")); order_by(SQLOrder(SQLField(F("grid") + Max("points"), "best")))`
    # printed `ORDER BY "best"` and dropped its expression without a word — the two memo keys are equal,
    # so the #1004 check below never saw it, and a `custom_as` projection (`"best" => "points"`) did not
    # reach that check at all. The term is rendered below, as an unlabelled expression is; a term that
    # is the projection's own expression then costs a second render of it, which returns the same rows
    # — except under DISTINCT on PostgreSQL when the expression binds: the second render numbers its
    # values afresh (`$2` against the projection's `$1`), so the #76 guard below refuses it, as
    # PostgreSQL itself would. SQLite's `?` text matches and it runs. Accepted as an error on one engine
    # only (#1061, case 4): the engine that answers gives what the query means, and `order_by("x")`
    # names the projection on both.
    labelled = _is_labelled_term(v_field_copy)
    for i in (v_field_copy._as === nothing || labelled ? () : eachindex(instruc.select))
      isassigned(instruc.select, i) || continue
      value = instruc.select[i]

      selected_alias = value.custom_as !== nothing ? value.custom_as : value._as
      selected_alias == v_field_copy._as || continue
      # #1004: a GENERATED name can be one spelling of two things. `values("raceid__@year")` is output
      # as `raceid__year`, which is also the path to the related race's `year`, and the term here
      # matched on that name alone. Only a name nobody chose can collide (a chosen one is
      # `custom_as`), and only when the memo keys differ — the same key is the same expression.
      if value.custom_as === nothing && memo_key(value) != memo_key(v_field_copy)
        # A term that is not a plain path names its expression outright, so it is not the projection
        # that happens to share its output name: `values("raceid__year"); order_by("raceid__@year")`
        # matched the COLUMN and sorted by it, and `order_by(Joined("raceid", "year"))` beside it
        # sorted by the foreign key's column instead of the joined copy's. Rendered afresh below
        # instead — or matched by key through `_projected_output_name`.
        (_is_transform_term(v_field_copy) || !(v_field_copy.field isa String)) && continue
        # A plain path that reaches a related column, matched against a TRANSFORM's generated name,
        # means that column as much as it names the projection: refused, as #703 refuses the filter.
        # One that reaches nothing keeps the alias — `values("date__@day"); order_by("date__day")` is
        # documented and integration-tested. (A joined copy named after its foreign key reaches this
        # point too — the #484 shape — and keeps ordering by the copy, as it always has; #1004 is
        # about the transform's name.) The DECLARED projection is what the message spells:
        # `instruc.select[i]` holds it rendered, and `get_select_query` fills the two index for index.
        declared = object.values[i]
        declared isa SQLField && _is_transform_term(declared) &&
          _path_names_related_column(object, v_field_copy.field) &&
          _refuse_order_alias_collision(v_field_copy.field, declared)
      end

      found_in_select = true
    end

    # #423: the projection test comes FIRST. It used to be nested inside the `instruc.cache` hit
    # below, and the two disagree about where a projection's chosen name is stored:
    #
    #     values("s" => "parent__sku")  ->  _as = "parent__sku"   custom_as = "s"
    #     values("c" => Count("id"))    ->  _as = "c"             custom_as = nothing
    #
    # For a field-path projection the PATH becomes `_as` and the chosen name goes to `custom_as`;
    # for a function the chosen name becomes `_as` outright. `get_select_query` caches under `_as`,
    # so the cache has no "s" entry, the `haskey` missed, and control fell through to
    # `_get_select_query("s")` — which resolves "s" as a physical column of the base model. That is
    # an `UnknownFieldError` for a name like "s", and something worse for a name that happens to
    # match a real column: `values("note" => "qty"); order_by("note")` silently emitted
    # `ORDER BY "Tb"."note"`, sorting a DIFFERENT column than the one projected under that name.
    # Aggregate and window aliases escaped only because their chosen name IS `_as`, so the cache
    # key happened to match — which is exactly the asymmetry users reported.
    #
    # The branch inversion itself changes exactly one combination — found_in_select && cache-miss,
    # which used to fall through to `_get_select_query`. The other three are byte-identical, and
    # both the #76 DISTINCT guard and the `instruc.group` push below stay gated on
    # `!found_in_select`, so neither is reachable from the new branch.
    #
    # #423 also moved a second combination — found_in_select && cache-HIT — via an ambiguity guard
    # that used to sit in the loop above: `values("note", "note" => "qty")` rendered two output
    # columns named "note" over different expressions and previously emitted `ORDER BY "note"`,
    # which PostgreSQL rejected at execution. #441 retired that guard and moved the refusal to
    # `values()` itself, so this combination is now unreachable from here — the declaration throws
    # before `order_by` is ever consulted. Recorded because the branch inversion's "exactly one
    # combination" claim above was true only alongside it.
    # #474: the memo key for this term, resolved once. It is `_as` for everything except a CTE
    # handle, whose `_as` is deliberately spelled like a field path (#444) and must not share an
    # entry with one. Note the branch below still emits `_as` — that is the SELECT alias the
    # database sees, which is a different thing from the key this build memoizes under.
    order_cache_key = memo_key(v_field_copy)
    # #587: the values this term binds, read back after rendering so the GROUP BY copy below can
    # carry them too. Empty on the alias and memo branches, which bind nothing; empty on PostgreSQL
    # always (`parameter_mark` holds no bucket there).
    order_params = Any[]
    # #894: what ORDER BY prints when it is not `v_field_copy.field` — a SQLite interval's
    # milliseconds. Kept apart from the field on purpose: the field is what the memo write and the
    # #76 DISTINCT guard below read, and neither may see an ordering-only rewrite.
    order_expr = nothing
    interval_name = nothing   # the alias `order_expr` re-renders, for the old-SQLite NULL flag
    interval_node = nothing   # #1313: or the term's own expression, rendered in its milliseconds
    alias_name = nothing      # #1130: the projection this term prints by its output name
    # #1115: whether an unprojected term joins GROUP BY. Only the render branch below can say no — the
    # alias, memo and projected-name branches never hold an aggregate or a window.
    groups_term = true
    if found_in_select
      # Use the alias name instead of the expression to avoid double parameterization.
      # Most databases (PG, SQLite, MySQL) support aliases in ORDER BY.
      #
      # #894: except an interval on SQLite, whose alias is its `HH:MM:SS` text — `"100:00:00"`
      # sorts before `"99:00:00"`. It orders by its milliseconds instead, rendered again here (and
      # bound again, under `:order`). Not `_sqlite_interval_ms` over the alias name: inside an ORDER
      # BY expression SQLite resolves a name to a FROM column BEFORE a result alias, so
      # `values("time" => Max("time")); order_by("time")` would sort by the raw column.
      interval = _render_projected_interval_ms(v_field_copy._as, instruc)
      interval === nothing || (order_expr = first(interval); interval_name = v_field_copy._as)
      alias_name = v_field_copy._as
      v_field_copy.field = quote_identifier(v_field_copy._as, instruc.connection)
    # #478: bound INSIDE the condition, so the hit cannot outlive the branch that consumes it. The
    # `else` arm below resolves through `_get_select_query`, which reaches
    # `_get_filter_query(::SQLTypeField)` and can write this very key — so a read hoisted above the
    # branch would be stale by the time the write guard further down consults it. Keeping the
    # binding scoped is what makes that mistake unavailable rather than merely commented against.
    #
    # #587: the memo is reused ONLY for a node kind that never binds a parameter — a String path
    # (which must keep it: `_cache_join` files the resolved selectors of CTE `join_field` paths
    # under these keys), a CTE or joined-copy handle, an outer reference. A memoized expression that
    # DID bind (`values("q" => "ts__@yyyy_q"); order_by("ts__@yyyy_q")`) carries `?`s whose values
    # sit in `:select`; reusing its text here printed nine markers into ORDER BY with nothing bound
    # for them — SQLite refused the statement. Gated negatively so a future node type that binds
    # lands on the safe path by default.
    #
    # #1138: not a labelled path either. `SQLField("grid", "best")` is keyed by its label, so beside
    # `"best" => Max("points")` the hit is the AGGREGATE's entry and the term ordered by `MAX(points)`.
    elseif !labelled && v_field_copy.field isa Union{String,SQLTypeCTE,SQLTypeJoined,OuterRefObject} &&
           (order_cached = memo_projection(instruc, order_cache_key)) !== nothing
      v_field_copy.field = order_cached.field
    # #587: a binding expression that IS projected, under another output name, orders by that
    # name — the same thing the `found_in_select` branch does when the names agree. Rendering it
    # afresh would bind its operands a second time; on PostgreSQL that also renumbers the `$N`s,
    # so the ORDER BY term stops being byte-identical to the projection and a DISTINCT query the
    # #76 guard (and PostgreSQL itself) used to accept is refused. The alias binds nothing on either
    # engine and is legal under DISTINCT by construction. Only a binding node takes this branch:
    # a String path or a handle keeps its memoized selector above, so their SQL is unchanged.
    #
    # #1138: not a labelled term, whose key is its label: `values("y" => "grid")` is keyed
    # `(:base, "grid")`, so `SQLField(F("points") * 2, "grid")` ordered by `"y"` — by `grid`.
    elseif !labelled &&
           (projected_as = _projected_output_name(instruc, order_cache_key)) !== nothing
      interval = _render_projected_interval_ms(projected_as, instruc)   # #894, as above
      interval === nothing || (order_expr = first(interval); interval_name = projected_as)
      alias_name = projected_as
      v_field_copy.field = quote_identifier(projected_as, instruc.connection)
      found_in_select = true
    else
      # `_get_select_query(::SQLTypeFunction)` also records an `agg_sources` entry per render, so
      # a re-rendered aggregate term appears there twice — harmless to `_check_aggregate_fanout`,
      # which reasons per entry and reaches the same verdict for a duplicate.
      mark = parameter_mark(instruc)
      # #932: a term rendered here is not projected, so it is pushed into GROUP BY whole below
      # (`push!(instruc.group, v_field_copy.field)`) — a GROUP BY key, like a grouped projection.
      # Not when it holds an aggregate or a window: neither is a valid grouping key (both engines
      # reject the statement), so the term keeps the clause's checked phase (review of #932). Resolved,
      # so an aggregate read through an alias (`When("n__@gt" => 1, …)` over `"n" => Count(…)`) counts.
      #
      # #1115: and it is not pushed either. The render answered this question while the push below
      # never asked it, so `order_by(SQLOrder(SQLField(Max("number"), "o")))` printed
      # `GROUP BY 1, MAX(…)`. Django's `get_group_by_cols`: an aggregate is evaluated per group and
      # contributes nothing, a window contributes its OVER terms, which `_group_window_terms!` groups
      # (#789). The columns a MIXED term reads outside its aggregate are the #798 guard's, which
      # checks the terms recorded in `ungrouped_order_terms` below. The window half is resolved too,
      # so a window reached through an alias (`When("r" => 1, …)` over `"r" => Rank(…)`) counts.
      order_node = v_field_copy.field
      # #1599 layer 5: the term's node is a `FieldPart`, so each question is asked at the member's type.
      groups_term = !_with_field_part_open(_resolved_contains_agg, order_node, instruc) &&
                    !_with_field_part_open(_resolved_window, order_node, instruc)
      # #1313: on SQLite an interval with a millisecond form orders by it, as its alias and an
      # unprojected `DurationField` path do (#894); a labelled term (`SQLOrder(SQLField(F("time"), "x"))`)
      # sorted its `HH:MM:SS` text. One render gives both forms with the same parameters in the same
      # order: the text stays the term's SQL, which GROUP BY, the #76 guard and the memo read, and
      # ORDER BY prints the milliseconds. Not a `Value` literal: one constant orders nothing, and its
      # millisecond form would change the text the #76 guard matches against its projection.
      if _interval_as_ms(instruc.connection) && !(order_node isa SQLText) && _with_field_part_open(_interval_ms_candidate, order_node)
        # #1599 layer 6: the term rendered at its member's type (`_interval_operand_scoped`, above). A closure over
        # `order_node`, a union of the slot's members, had a type with an unbound parameter, and a trimmed image
        # had no code for the call that took it (the untyped `list()` with an `order_by` stopped here).
        text, ms, _ = _with_field_part_open(_interval_operand_scoped, order_node, instruc,
                                            _with_scope(instruc.scope; group_key = groups_term))
        v_field_copy.field = text
        ms === nothing || (order_expr = ms; interval_node = order_node)
      else
        v_field_copy.field = _render_order_term(order_node, instruc, groups_term)
      end
      order_params = bound_since(mark)
      # #1311 (review): a term rendered here orders by the expression itself (a labelled
      # `SQLOrder(SQLField(x, "v"))`), so an interval with no millisecond form would sort its text on
      # SQLite, as its alias did. Refused the same way, naming the term's label and the CTE spelling;
      # render first, then type.
      # #1599 layer 6: the walk's result asserted `Bool` (every `_interval_ms_candidate` method returns one), so `!` is
      # not a run-time dispatch on the walk's untyped open arm, which the trimmed untyped `list()` stopped at.
      if _interval_as_ms(instruc.connection) && !_stores_interval_as_units(instruc.connection) &&
         !(_with_field_part_open(_interval_ms_candidate, order_node)::Bool) &&
         _with_field_part_open(_expression_kind, order_node, instruc) isa CInterval
        label = v_field_copy._as
        throw(label isa AbstractString ? _unordered_interval_alias_error("`order_by`", label) :
                                         _unordered_interval_error("order_by", instruc.connection))
      end
    end
    # #540: no render-time re-validation. `SQLOrder` is an immutable struct whose inner constructor
    # runs the #77 whitelist, so `v.orientation` is ASC or DESC by construction and nothing can have
    # rewritten it since — the constructor is the only writer.
    # #894: a `DurationField` column that is not projected orders by its stored text's milliseconds
    # on SQLite. The column reference binds nothing, so repeating it costs no parameter.
    if order_expr === nothing && !found_in_select && _orders_as_sqlite_interval(v.field, instruc)
      order_expr = _interval_text_as_ms(v_field_copy.field, instruc.connection)
    end
    orientation = v.orientation
    placement = _nulls_placement(orientation, v.nulls)
    # #894: before SQLite 3.30 the NULL placement is emulated with a flag. A re-rendered interval that
    # binds gets a second render of the same projection as that flag (see `_order_term_sql`); one that
    # binds nothing, and a bare column's millisecond parse, are their own flag.
    null_flag = nothing
    if order_expr !== nothing && occursin('?', order_expr) && _emulates_nulls_order(instruc.connection)
      interval_name === nothing ||
        (null_flag = first(_render_projected_interval_ms(interval_name, instruc)))
      # #1313: a term's expression is rendered again for its flag, as an alias's projection is. Its
      # GROUP BY copy holds the first render's values (`order_params`), so this one is the flag's alone.
      interval_node === nothing ||
        (null_flag = _with_field_part_open(_interval_ms_flag_scoped, interval_node, instruc,
                                           _with_scope(instruc.scope; group_key = groups_term)))   # #1599 layer 6: as above
    end
    # #1130: the flag of a term printed as its alias, where a table the query reads has a column of
    # that name. Inside an expression MySQL, and SQLite before 3.30, read the name as that column
    # before the alias, so `(laps IS NULL)` over `values("laps" => "position")` tested the never-NULL
    # `laps` column and the NULLs sorted where the engine puts them, silently. The flag is the
    # projection's own SQL instead. A bare `ORDER BY laps` reads the alias, so the term keeps it.
    if order_expr === nothing && alias_name !== nothing && _emulates_nulls_order(instruc.connection)
      from_columns === nothing && (from_columns = _from_column_names(object, instruc))
      if alias_name in from_columns
        order_expr = v_field_copy.field
        null_flag = _projection_null_key(alias_name, instruc)
      else
        push!(_alias_null_keys!(instruc), alias_name)   # rechecked once every join exists
      end
    end
    # #1497: an ordering over an uncast JSON key is refused on every engine, as `Max` is (#1491). A term
    # printed as a projection's name orders that projection, so the projection is what is asked.
    order_source = alias_name === nothing ? nothing : _projected_source(memo_key(:base, alias_name), instruc)
    _refuse_uncast_json_key(_JSONKeyOrdering("order_by", :quoted, true),
                            order_source isa SQLTypeField ? order_source : v.field, instruc)
    push!(instruc.order, order_expr === nothing ?
      _order_term_at(v_field_copy.field, orientation, placement, instruc.connection, nothing) :
      _order_term_at(order_expr, orientation, placement, instruc.connection, null_flag))
    # Cache the resolved selector, but NEVER overwrite one that is already there (#404). The
    # `found_in_select` branch above deliberately degrades `field` to the bare SELECT alias — legal
    # in ORDER BY, invalid anywhere else — and since #404 moved this call ahead of
    # `build_row_join_sql_text`, that render reads this cache: Phase 1 resolves cjoin ON conditions
    # through `_get_filter_query(::SQLTypeField)`, which returns the memoized projection's `.field`
    # verbatim. Clobbering here put `"parent__sku"` (a projection alias) into an ON clause, which
    # both backends reject. The existing entry is the fully-qualified selector and is strictly
    # better for every reader; only a freshly resolved path has nothing to preserve.
    #
    # #423 adds the second half of the same rule. Inverting the branches above made
    # `found_in_select` reachable on a cache MISS, so this would newly write the degraded alias
    # under the caller's chosen name — the poisoned form the #404 clause above exists to keep out
    # of the join render, arriving by a new route. DEFENSIVE, not demonstrated: no query shape is
    # known that reads `instruc.cache` under a `custom_as` alias, so removing this would probably
    # not turn the suite red. It costs one boolean, and a bare alias is legal in ORDER BY and
    # nowhere else, so it is never worth caching under any circumstances.
    #
    # #478: this reads the memo HERE rather than reusing the branch's hit. The `else` arm above
    # resolves through `_get_select_query`, which reaches `_get_filter_query(::SQLTypeField)`
    # (`filter_nodes.jl`) and can write this very key as it goes — so any read taken before the
    # branch is stale by now, and reusing one would clobber a fresh entry with the possibly-degraded
    # `v_field_copy`. That is exactly the poisoned-entry class the #404 and #423 clauses above exist
    # to prevent. One extra lookup on a path already doing several.
    # A `nothing` key never reaches the write (a MethodError there, deliberately: see the writer note in
    # `memos.jl`). Its one source is a term with no name, `SQLField(x)`, which is refused just before it.
    #
    # #1138: a labelled term is not cached either. Its key is its LABEL, so the write filed this term's
    # render under a name it does not resolve to, and a later String term of that name read it back:
    # `order_by(SQLOrder(SQLField(F("points") * 2, "grid")), "grid")` sorted twice by `points * 2`
    # (and on SQLite printed two `?` for one bound value). Gated on a key being present, so a term with
    # no name at all (`SQLField(x)`, which classifies as labelled) reaches the refusal.
    if !(found_in_select || (labelled && order_cache_key !== nothing) ||
         memo_projection(instruc, order_cache_key) !== nothing)
      order_cache_key === nothing && _unlabelled_order_error()
      memo_projection!(instruc, order_cache_key, v_field_copy)
    end

    if !found_in_select
      # #76: Under DISTINCT, an ORDER BY term that is not part of the projection is rejected by
      # PostgreSQL and the SQL standard (SQL Server / Oracle / DB2 / default-mode MySQL all reject
      # it), while SQLite silently runs it with a nondeterministic DISTINCT/order interaction. Refuse
      # it on both backends so the two stay aligned. Match on the resolved SQL *expression*
      # (v_field_copy.field was resolved just above), not the base column: PG rejects `ORDER BY
      # DATE(x)` even when `x` is projected, yet accepts an aliased column (`SELECT x AS y ... ORDER
      # BY x`) — expression membership captures both. Skip when there is no explicit projection
      # (`SELECT DISTINCT *`) or the projection carries a `*` wildcard that already covers the column.
      if object.distinct && !isempty(object.values) && !any(_is_wildcard_projection, object.values)
        distinct_expr = _field_part_text(v_field_copy.field)
        in_projection = false
        for i in eachindex(instruc.select)
          isassigned(instruc.select, i) || continue
          if _field_part_text(instruc.select[i].field) == distinct_expr
            in_projection = true
            break
          end
        end
        if !in_projection
          # Keep the suggestion generic (`.values(...)`) rather than echoing v_field_copy._as: for a
          # transform order term the alias is the internal name (e.g. "created_at__date"), which is NOT
          # valid input syntax to paste back (the user wrote "created_at__@date"), so a specific token
          # would mislead. The offending term is still named in the diagnosis.
          throw(QueryBuildError(
            "DISTINCT query cannot ORDER BY \e[4m\e[31m$(v_field_copy._as)\e[0m: it is not in the " *
            "SELECT DISTINCT projection. PostgreSQL (and the SQL standard) rejects this; SQLite " *
            "would return rows in a nondeterministic order. Add the ordering column or expression " *
            "to \e[4m\e[32m.values(...)\e[0m so it is projected, or drop " *
            "\e[4m\e[32m.distinct()\e[0m and order by an aggregate if you meant one row per key."))
        end
      end
      # #1115: the DISTINCT guard above still runs for an aggregate or window term; only the grouping
      # is skipped, and the term is recorded for the #798 guard instead. The push and the copy below
      # move together — a copy without its push binds values no marker consumes, the #587
      # misalignment from the other side.
      groups_term || (push!(_ungrouped_order_terms!(instruc), v.field); continue)
      push!(instruc.group, v_field_copy.field)
      # #587: GROUP BY prints this same string — `?`s included — BEFORE HAVING and ORDER BY, so on a
      # positional backend the values the term bound are needed a second time, under `:group`.
      # Gated on `instruc.aggregate`, which is final here (its only writer is `get_select_query`,
      # which ran first) and is the exact condition under which `query` prints a GROUP BY clause:
      # copying for a non-aggregate query would bind values no marker consumes — the mirror image
      # of the defect. No-op on PostgreSQL, which prints the same `$N` twice and binds it once.
      instruc.aggregate && copy_parameters_to!(instruc, :group, order_params)
    end

  end
  return nothing
end
