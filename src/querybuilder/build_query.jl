# `build` — one query object to one `InstructionObject` (#130 split the rest of this file out):
# it drives `build_select.jl` and `build_filter.jl`, renders the JOIN clauses row by row, groups
# the columns a window reads, and refuses an aggregate fan-out or a mixed grouping before any SQL
# runs.

# #789 — the columns a window READS join GROUP BY. Django's `Window.get_group_by_cols`.
#
# An aggregating statement must group every column it reads outside an aggregate, and a window's
# `PARTITION BY` / `ORDER BY` reads columns without projecting them. #776 made `Lag(Sum(…))` set the
# aggregate flag, so its projected neighbours were grouped, but a column named only inside `OVER (…)`
# was not: PostgreSQL raised `GroupingError`, and SQLite collapsed the statement onto one arbitrary
# row per group, silently. The same held for a plain `Rank()` beside a `Sum(…)`. This is the implicit
# grouping `get_order_query` already applies to a query-level ORDER BY term outside the projection
# (its `push!(instruc.group, …)`, in `build_select.jl`), extended to the window's own ORDER BY and
# PARTITION BY.
#
# Runs after `get_order_query`, so the group set it deduplicates against is complete, and before
# `_check_grouped_correlation`, which reads the final set. `instruc.aggregate` is final by then (its
# only writer is `get_select_query`). The terms were recorded by `_build_over_clause` as they
# rendered, so each keeps that render's text and values: on a positional backend the values are
# needed a second time under `:group`, exactly as #587's are, and a second render would bind them twice.
#
# A term is left out when grouping it again would change nothing, and only when that is provable:
#   - placeholder-free text already grouped — a projected column (`GROUP BY 1`), or an ORDER BY term.
#     Text alone cannot decide it for a binding term: `F("points") + 1` and `+ 2` render the same `?`.
#   - an exact repeat, text and values, of a term this pass already grouped.
# A missed duplicate is legal and merely noisy; a wrong one would drop a grouping.
function _group_window_terms!(instruc::SQLInstruction)
  instruc.aggregate || return nothing
  _lazy_isempty(instruc.window_group_terms) && return nothing
  grouped_text = Set(_grouped_expressions(instruc))
  seen = Set{Tuple{String,Vector{Any}}}()
  for term in instruc.window_group_terms::Vector{Tuple{String,Vector{Any}}}
    sql, params = term
    term in seen && continue
    push!(seen, term)
    binds = occursin('?', sql) || occursin(r"\$\d", sql)
    (!binds && sql in grouped_text) && continue
    push!(instruc.group, sql)
    copy_parameters_to!(instruc, :group, params)
  end
  return nothing
end

# The JOIN clauses, one row at a time in `row_join` order. Each row's ON conditions render where the
# row is emitted, so on a positional backend their values bind in the order their markers appear
# (#421) by construction: a condition renders in exactly one place, and nothing it renders can land on
# another row.
#
# That used to be false. A `cjoin_on` condition naming a path (`"driverid__code"`) joined that path
# WHILE it rendered, after its own row. So every condition was pre-rendered first (Phase 1), the SQL
# text was scanned for each alias and a forward reference moved onto the later join it named
# (Phase 1b), and each fragment carried its own values so SQLite still bound in text order
# (`OnExtra`). Binding retired all three — #977 for path joins, #982 for `cjoin_on`: every row a
# condition can name is built before this runs, and `_assert_condition_added_no_join` raises when one
# is not, for every row kind.
#
# Context: every value lands in `:join`, under one `with_bucket` that restores the caller's bucket
# on return (#936, #939). It used to be set ungated per row, a belt-and-braces switch: the nested
# renders a condition can hold already restored the bucket by hand. They now restore through
# `with_bucket` structurally, so one scope covers the loop. A subquery in a condition may declare its
# own CTE (#1292): its `:cte` values are lifted with the rest of its run into this bucket, where its
# markers sit (`test_parameter_alignment_nested.jl`, Rep B); an `Exists(...)` too since #1523.
function build_row_join_sql_text(instruc::SQLInstruction)
  @pormg_debug false
  with_bucket(instruc, :join) do
    for idx in 1:length(instruc.row_join)
      value = instruc.row_join[idx]
      b_quoted = safe_table_identifier(value.b, instruc.connection)
      alias_b_quoted = quote_identifier(value.alias_b, instruc.connection)

      # #44: a CROSS-joined CTE (no join_field) has no key columns and no ON — the correlation is
      # supplied by the main query's F() filter(s) in WHERE. The row kind carries no conditions, and no
      # condition can move onto it any more (#424 was a predicate relocated here and dropped).
      if value isa CrossJoin
        push!(instruc.join, """ CROSS JOIN $b_quoted AS $alias_b_quoted """)
        continue
      end
      instruc.defer_outer_join_check || _require_outer_join(instruc.connection, _join_how(value))

      # #985: under the row's join scope, so every column the conditions render is checked against the
      # rows this ON clause may name (`_record_join_column`).
      conditions = _join_row_conditions(instruc, idx, value)
      if value isa AnchorlessJoin
        # #45: anchor-less join — the ON clause is entirely the caller's conditions (no equi-anchor).
        # Never empty: binding refuses an ON clause that never names this alias (#448), which an empty
        # one cannot, and `_cjoin_on` refuses an empty `on` at the call.
        on_clause = join(conditions, " AND ")
        # #174: kept, markers and all, for a correlated UPDATE … FROM to carry into its WHERE.
        _cjoin_on_rendered!(instruc)[value.alias_b] = conditions
      else
        alias_a_quoted = quote_identifier(value.alias_a, instruc.connection)
        # #394: escape-only, because on every model-join branch these are PHYSICAL columns
        # (`Models.model_column`). The one exception is a CTE join, where `key_b` is the CTE's
        # projection ALIAS (`build_joins.jl` builds the `CteJoin` with `key_b = cte_table_key`). That name is
        # not unguarded: `_build_row_join` raises `UnknownFieldError` unless it matches a field of
        # the CTE model, and that field came from a `values()` alias, which `_query_select` renders
        # through the fail-closed `quote_identifier`. So the strict check happens where the caller
        # wrote the name, exactly as it does for the CTE name itself since #394.
        # Only the two keyed kinds reach this branch (#487): `CrossJoin` and `AnchorlessJoin` left above.
        # #1599 layer 5: a new name for the narrowed row; reassigning `value`, which the ON-clause closure
        # above captures, boxed it (`Core.Box`), and every read of it was a run-time call.
        keyed = value::Union{ModelJoin,CteJoin}
        key_a_quoted = safe_column_identifier(keyed.key_a, instruc.connection)
        key_b_quoted = safe_column_identifier(keyed.key_b, instruc.connection)
        on_clause = "$alias_a_quoted.$key_a_quoted = $alias_b_quoted.$key_b_quoted"
        for sql in conditions
          on_clause *= " AND $(sql)"
        end
      end

      push!(instruc.join, """ $(value.how) JOIN $b_quoted AS $alias_b_quoted ON $on_clause """)
    end
  end
  return nothing
end

# #1422: a RIGHT or FULL join is a capability row, refused before any SQL on a backend that lacks it
# (MySQL has no `FULL JOIN`; SQLite has neither before 3.39.0). This is the one place every join row
# with a join type is emitted (`on()`, `cjoin`, `cjoin_on`, a CTE's `join_type`, a `ForeignKey(how =
# …)` path join), so one check covers them all; it names the join type, which is what every one of
# them was given. A read and a `delete` print it verbatim (a delete's key selection,
# `_key_selection`), so they are checked here.
#
# `update()` is not (#1431): which statement it prints is decided only after SET renders, and only one
# of its three shapes prints the join type. A keyed update's key selection does, so it checks there
# (`_require_outer_joins`). A keyless model's constant-SET update takes the EXISTS fence alone, which
# rewrites RIGHT to INNER and FULL to LEFT (`_target_predicate`) and so never asks the engine for an
# outer join: refusing it refused a feature the statement does not use. An update whose SET reads a
# joined column takes UPDATE … FROM, which joins through its FROM list and never prints a join type
# either: it refuses a LEFT or FULL join on every engine and runs a RIGHT one as the INNER it means (#1430).
#
# #1599 layer 5: `conn` is the instruction's connection, a union of the abstract engine types, so the one
# compiled body takes it unspecialized; specialized on it, the call had no compiled target in a trimmed
# image (the read stopped at `_require_outer_join(::SQLiteConnectionPool, ::String)`). The capability
# check reaches the pool at its concrete type through `with_pool` (`_require_outer_join_feature`).
function _require_outer_join(@nospecialize(conn), how::AbstractString)::Nothing
  how == "RIGHT" && return _require_outer_join_feature(conn, :right_joins, "join_type = \"RIGHT\"")
  how == "FULL" && return _require_outer_join_feature(conn, :full_joins, "join_type = \"FULL\"")
  return nothing
end
# A pool PormG builds is walked to its concrete type (`with_pool`'s closed set); anything else, a test's
# bare value included, makes the call it made before, one dynamic call.
@noinline function _require_outer_join_feature(@nospecialize(conn), feature::Symbol, what::String)::Nothing
  conn isa _SQLEngine && return with_pool(_require_feature_on, conn, feature, what)
  return _require_feature(conn, feature, what)
end
_require_feature_on(pool, feature::Symbol, what::String)::Nothing = _require_feature(pool, feature, what)
# Imported, not reached as `PormG.ConnectionPool.with_pool`: `PormG` is a non-constant global here.
import PormG.ConnectionPool: with_pool

# One row's ON conditions, rendered under its join scope (#985), with the row at its concrete type
# (#1599 layer 5). The row is read off `row_join` at the abstract `JoinRow`, so a closure capturing it had a
# type only known at run time, and the call into `_join_scope` had no compiled target in a trimmed image
# (the read stopped at `_join_scope(…, ::ModelJoin)`). One arm per row kind; a row type defined elsewhere
# takes the one dynamic call, behind `@noinline`.
@noinline function _join_row_conditions(instruc::SQLInstruction, idx::Int, @nospecialize(row::JoinRow))::Vector{String}
  row isa ModelJoin && return _join_row_conditions_at(instruc, idx, row)
  row isa CteJoin && return _join_row_conditions_at(instruc, idx, row)
  row isa AnchorlessJoin && return _join_row_conditions_at(instruc, idx, row)
  row isa CrossJoin && return _join_row_conditions_at(instruc, idx, row)
  return _join_row_conditions_other(instruc, idx, row)
end
_join_row_conditions_at(instruc::SQLInstruction, idx::Int, row::JoinRow) =
  _join_scope(() -> _render_on_conditions(instruc, row), instruc, idx, row)
@noinline _join_row_conditions_other(instruc::SQLInstruction, idx::Int, @nospecialize(row::JoinRow)) =
  _join_row_conditions_at(instruc, idx, row)

# Every join row of a build whose check was deferred, for a statement that prints them verbatim.
function _require_outer_joins(instruc::SQLInstruction)::Nothing
  for row in instruc.row_join
    row isa CrossJoin && continue
    _require_outer_join(instruc.connection, _join_how(row))
  end
  return nothing
end

# One row's ON conditions, rendered in vector order — the order their markers appear in. `instruc.alias`
# is not remapped (#946): binding put each column on its row, and what is still under the base alias
# genuinely names the base row, above all an `OuterRef` in a nested `Subquery`.
function _render_on_conditions(instruc::SQLInstruction, value::JoinRow)::Vector{String}
  out = String[]
  for condition in _on_conditions(value)
    _guard_no_aggregate_on_condition(condition, value, instruc)   # #917
    rows_before = length(instruc.row_join)
    push!(out, _get_filter_query(condition, instruc))
    # #977/#982: binding built every row a condition can name before anything rendered, so a row
    # appearing now is a binding gap, not a join to emit.
    _assert_condition_added_no_join(instruc, value, rows_before)
  end
  return out
end

function build(object::SQLObjectQuery;   # #1698: the body stores it in `InstructionObject.object::SQLObjectQuery`
  table_alias::Union{Nothing,SQLTableAlias}=nothing,
  connection::Union{Nothing,_SQLEngine}=nothing,
  parameters::Union{Nothing,ParamCollector}=nothing,   # #1698: the closed collector set
  outer::Union{Nothing,SQLInstruction}=nothing,
  # #1002: the statement only asks whether a row matches — an `EXISTS`, an `IN (…)`, a mutation scoped by
  # `pk IN (…)` — so a repeated base row cannot be observed and the cardinality check does not apply.
  # Off by default: a caller that forgets it is checked, not let through.
  semi_join::Bool=false,
  # #1002: the caller collapses repeated rows itself, as `count(distinct = true)`'s `SELECT DISTINCT`
  # derived table does — the `distinct()` exemption for a terminal that does not set it on the query.
  distinct_rows::Bool=false,
  # #1002: projected paths a terminal cleared before building (`count()`, `exists()`), which still
  # declare their joins — `count()` counts the rows `list()` returns.
  declared_paths::Vector{String}=String[],
  # #1130: the statement is an UPDATE or DELETE of `object`'s table (the predicate a mutation scopes
  # its rows by), so a membership subquery on an engine that cannot read the table it writes is read
  # through a derived table (`_materializes_target_key_set`).
  mutation::Bool=false,
  # #1431: the caller checks the RIGHT/FULL capability rows against the statement it prints, which is
  # not always this build's join text (`update()`; see `_require_outer_join`).
  defer_outer_join_check::Bool=false,
  # #2079: collects the alias of every row a filter reads (`RenderScope.set_reads`), for the check a mutation makes before
  # its statement is built (`_refuse_unread_join_condition`). `nothing` everywhere else.
  where_reads::Union{Nothing,Set{String}}=nothing,
  # #1557: the CTE whose body this build renders ("" for none), and whether the query declaring it is
  # correlated, for the `OuterRef` refusal.
  cte_body::String="",
  cte_body_correlated::Bool=false,
  # #1624: what each CTE body's build derived (`CTEState`), from the `build_cte_clause` call that
  # rendered this statement's WITH. `nothing` when no WITH is rendered (`update()`, `bulk_update`).
  cte_state::Union{Nothing,Dict{String,CTEState}}=nothing)

  return _with_connection(object; connection = connection) do settings, connection, conn_key
    ensure_transaction_scope(object.model, connection)
    # `table_alias`, `parameters` and `object` are each bound ONCE here, in the order the build used to
    # assign them, and never reassigned below. A closure that reassigns what it captures boxes it (#1693):
    # `object` was, through the inner closures that read it, until this `let` assigned it in its header.
    #
    # #492: `object` is resolved here: `"<cte>__<col>"` string paths become `CTE(...)` handles, and an
    # ambiguous name is refused. This runs before anything reads a projection or a predicate, because it
    # is the first moment the CTE registry is final. Doing it at `.filter()` / `.values()` / `.on()` time
    # instead makes the answer depend on whether `.with()` was called first, which is precisely the #434
    # defect whose call-time check `_on` records removing.
    #
    # #1624: it returns a VIEW of `object` (the resolved `values`, `filter` and `order`, every other slot
    # shared) and writes nothing into `object` itself, so the build never mutates the handler it renders.
    # It needs only the CTE registry and the model, so it runs before the instruction exists, and the
    # instruction holds the view. A query with no CTE gets `object` back.
    let table_alias = table_alias === nothing ? SQLTbAlias() : table_alias,
        parameters = parameters === nothing ? get_parameter(connection) : parameters,
        object = _resolve_cte_string_paths(object)
      @pormg_debug false
      instruct = InstructionObject(text="",
        object=object,
        table_alias=table_alias === nothing ? SQLTbAlias() : table_alias,
        alias=get_alias(table_alias),
        connection=connection,
        parameters=parameters,
        outer=outer,
        cte_body=cte_body,
        cte_body_correlated=cte_body_correlated,
        mutation=mutation,
        defer_outer_join_check=defer_outer_join_check,
        cte_state=cte_state,
      )
      # `_django_app_label` rather than a bare `=== nothing` check (#345): an empty prefix is the absence of
      # one, and this must agree with `Model_to_str`/`get_model_name` or the two disagree about the same
      # connection. With `django_prefix: ''` the old spelling produced `django == "_"`, so the reverse-join
      # table fallback prefixed every unpinned table with an underscore.
      # #1698: set after construction, not as a keyword. The other keywords' values are each one concrete
      # type in a specialized instance of this closure (a keyword argument or a `let` binding); this one
      # is computed from `settings` at run time, a `Union{Nothing,String}`, which made the keyword
      # `NamedTuple` abstract, so the `@kwdef` constructor call was an unresolved `kwcall` in the trimmed
      # fixture's `list(T)` once the slots before it were closed. A keyword added here keeps that rule.
      app_label = Models._django_app_label(settings)
      instruct.django = app_label === nothing ? nothing : app_label * "_"   # TODO, remover

      # #977: the moment the registry is final (above) — every relation and `cjoin` link the join conditions could name
      # is declared now, so this is where they are bound onto their paths and checked (#962, #974).
      _bind_join_conditions!(instruct)

      # Each SQL section binds under its own bucket, so positional-parameter backends (SQLite) file every
      # value under the clause its `?` prints in. Every section is a `with_bucket` scope, so `build()`
      # hands its caller back the bucket it was entered with (#936, #939). A NESTED build is no exception:
      # it files its values under its own clauses too, which is what lets the nested render that called it
      # lift them out as one clause-ordered run (#432, `detach_nested_run!`). That replaced the old
      # `set_contexts=false` mode, in which a subquery inherited its parent's bucket and so lost the
      # clause roles the run sorts by; nothing reached that mode after #432.
      # #932 — the evaluation phase of each clause, for the #194 guard. Only clauses set it (see
      # `RenderScope`): the SELECT list and ORDER BY are evaluated after GROUP BY, WHERE and ON before it.
      # HAVING sets its own inside `get_filter_query`, and a grouping aggregate's argument in
      # `_render_function_typed`.
      with_bucket(instruct, :select) do
        with_scope(() -> get_select_query(object.values, instruct), instruct; phase = :group, introducer = :projection)
      end
      renamed_wildcard = _record_wildcard_projection_kinds!(instruct)

      with_bucket(instruct, :where) do
        # Two calls, so each has one concrete keyword type (#1698).
        where_reads === nothing ?
          with_scope(() -> get_filter_query(object, instruct), instruct; phase = :row, label = "a filter", introducer = :filter) :
          with_scope(() -> get_filter_query(object, instruct), instruct; phase = :row, label = "a filter", introducer = :filter,
                     set_reads = where_reads)
      end

      # #404: ORDER BY resolves HERE, before build_row_join_sql_text renders row_join into SQL. A path
      # named ONLY by order_by() is resolved through _get_select_query → _build_row_join, which APPENDS
      # to row_join; running after the render left that entry un-emitted, so the ORDER BY referenced an
      # alias the query never joined — a loud failure on both backends ("missing FROM-clause entry" /
      # "no such column"). Ordering a path that is also projected or filtered was always fine: it takes
      # the instruc.cache branch and discovers nothing.
      #
      # Only the position relative to the RENDER matters for CORRECTNESS. Whether this sits before or
      # after the cjoin loops below is immaterial there: every row a join condition names is built before
      # build_row_join_sql_text runs (#977, #982), whichever step appended it. It is
      # placed before them so the three "resolve everything" steps (select, filter, order) read as one
      # block. It is not free to move, though: the order joins are appended in decides ALIAS NUMBERING,
      # and test/unit/test_order_by_joins.jl pins concrete Tb_1/Tb_2/Tb_3 names, so a reorder rewrites
      # those expectations rather than passing silently.
      #
      # Context (#587): ORDER BY binds under its OWN bucket, `:order`, which `_BUCKET_ORDER`
      # (parameters.jl) flattens last — where the clause prints. It used to render under `:join` because
      # no bucket existed, and `:join` flattens BEFORE `:where`: an ordering expression that binds (the
      # `@yyyy_q` / `@yyyy_quad` labels bind nine operands) shifted every WHERE value by that many
      # positions, the counts still matched, and SQLite returned the wrong rows without an error.
      # PostgreSQL numbers `$N` at render and was always right. In a nested build the `:order` values are
      # lifted into text order by `detach_nested_run!` like any other clause's.
      with_bucket(instruct, :order) do
        with_scope(() -> get_order_query(object, instruct), instruct; phase = :group, label = "an order_by term",
                   introducer = :order_by)
      end
      _group_window_terms!(instruct)   # #789: after ORDER BY, which also extends GROUP BY

      # PATH loop — materialize the `cjoin` and `on()` joins that traversal did not already discover. This
      # ensures their conditions apply even in UPDATE/DELETE without explicit field paths. `row_path` is the
      # membership test that avoids materializing one twice.
      #
      # #977: an `on()`-only entry is built too. It used to only decorate whatever join traversal built
      # for the path, so with nothing else reaching it the predicate — and an explicit `join_type =
      # "INNER"` — vanished from the statement with no error. `on(path, …)` names its join; it now
      # declares it.
      # #932: join conditions — a `cjoin` filter, an `on()`, a `cjoin_on` ON — are evaluated per row.
      # The two loops below run under `:where`, the bucket they always ran under (ORDER BY used to reset to
      # it). Materializing a row binds nothing itself (`build_joins.jl` has no `add_parameter!`; every ON
      # value binds in `build_row_join_sql_text`, under `:join`), and the explicit scope keeps anything
      # they ever do bind where it was, instead of in `build()`'s caller's bucket.
      with_scope(instruct; phase = :row, label = "a join condition") do
        with_bucket(instruct, :where) do
          for (path, config) in object.custom_join
            _refuse_many_to_many_join_path(object, path)
            # Membership by CANONICAL path (#977): `row_path` holds each traversal's own spelling, so
            # `on("status", …)` must recognise a join `values("status_id__name")` built.
            key = _join_key(instruct, path)
            # #1002: `on(path, …)` / `cjoin` declares the join whether this loop builds it or traversal did.
            if any(p -> _join_key(instruct, p) == key, something(instruct.row_path, ()))
              _declare_join_key!(instruct, key)
              continue
            end
            _with_render_scope(() -> _build_row_join(_join_path_columns(object, path, config), instruct), instruct;
                       introducer = :join_path)
          end

          # ALIAS loop (#45) — materialize the anchor-less `cjoin_on` joins: no equi-anchor, explicit alias,
          # user-supplied ON.
          #
          # It does NOT consult `row_path` (#484). `row_path` records JOIN PATHS, and an alias is not one —
          # while both namespaces shared `custom_join`, an alias equal to a traversed ForeignKey path was
          # found there and the join was skipped entirely, leaving the statement naming a range variable it
          # never declared. The path loop above still needs the test, because a `cjoin` path IS what
          # traversal records. Two loops rather than one because the two namespaces materialize differently
          # — and the alias loop runs second, which is what keeps a `cjoin_on` join's generated-alias
          # numbering behind the joins traversal built (#480 reserves the declared aliases so they cannot
          # collide in either direction).
          #
          # #982: first the relation paths a `cjoin_on` ON clause names, so every row it can name precedes
          # it; then the aliases in dependency order (`_bind_cjoin_on_conditions!`). Each path goes through
          # the same `_build_row_join` call its column's render makes, so that render finds the row and adds
          # none.
          for segments in something(instruct.cjoin_on_paths, ())
            _with_render_scope(() -> _build_row_join(segments, instruct, as = false), instruct; introducer = :cjoin_on)
          end
          for user_alias in something(instruct.cjoin_on_order, ())
            _build_cjoin_on_row_join(object.alias_join[user_alias], user_alias, instruct)
          end
        end

        # #1002: every row exists now, and nothing has rendered (#977, #982) — the one cardinality check.
        for p in declared_paths
          rel = _relation_prefix(object, p)
          isempty(rel) || _declare_join_key!(instruct, rel)
        end
        if instruct.aggregate && instruct.join_reaches !== nothing
          for p in with_order_terms(_projected_paths, object)::Vector{String}   # #1599 slice C
            rel = _relation_prefix(object, lstrip(p, '-'))
            isempty(rel) || _order_join_key!(instruct, rel)
          end
        end
        shared = _settle_shared_joins!(instruct)   # #2067: an `on()` on a join another path reached first
        _promote_outer_joins!(instruct, shared)   # #1367: LEFT where an OR arm or `__@isnull => true` needs it
        _check_join_cardinality(instruct; semi_join = semi_join, distinct_rows = distinct_rows)

        build_row_join_sql_text(instruct)
      end

      _check_aggregate_fanout(instruct)      # #74: refuse silently-inflated aggregates over to-many joins
      _check_grouped_correlation(instruct)   # #194: refuse a correlated projection on an ungrouped column
      _check_mixed_grouping(instruct)        # #798: refuse a mixed column+aggregate term on an ungrouped column
      _refuse_late_shadowed_null_key(object, instruct)   # #1130: a NULL key alias a later join shadows
      renamed_wildcard && _name_wildcard_columns!(instruct, connection)   # #2080: last, after every reader of the select list and of the groups

      return instruct
    end
  end
end

# #1002 cardinality check -------------------------------------------------------------------------
# A join the caller did not ask for never repeats a base row. A projection, an `on()` path and a `cjoin`
# path ASK for a join's rows (`RenderScope.introducer`); every other join is one PormG adds to evaluate
# something — a filter, an ordering, a correlation, a `cjoin_on` condition — and must be to-one. A
# to-many join there repeated each base row once per related row, silently: `count()` counted the
# repeats, `aggregate()` summed them, `list()` returned them, and only an inflated COUNT/SUM/AVG met
# #74. This replaces the local guards that each answered it for one introducer (#992 for a `cjoin_on`
# condition; #74 still answers its own question, an aggregate over a join the caller DID ask for).
#
# Four things let a to-many evaluating join stand:
#   - the same join is also declared — the same alias, not another path to the same table;
#   - the query is `distinct()`, which collapses the repeats the caller can see;
#   - the build is a semi-join (`semi_join`): an `EXISTS`, an `IN (…)`, a mutation scoped by `pk IN (…)`,
#     where a repeated row is not observable. Its caller decides, because only it knows (`exists()`
#     without an offset is one; with an offset the repeats change the answer, so it is not);
#   - the query aggregates, so its rows are groups and #74 answers for the aggregates a repeat inflates.
#
# A `cjoin_on` condition is checked more strictly, as #992 did: only a declaration exempts it, and a
# reverse OneToOne is refused too. Its path is joined onto the base row before the alias, so an INNER
# join with no match drops the base row, which `distinct()` cannot restore and a LEFT `cjoin_on` was
# written to keep.
#
# Runs after every row exists and before anything renders (#977, #982), on the deduped `row_join`, in
# its order, so the first offending join is the one named.
function _check_join_cardinality(instruct::SQLInstruction; semi_join::Bool = false, distinct_rows::Bool = false)
  reaches = instruct.join_reaches
  reaches === nothing && return nothing
  # An aggregating query returns one row per group, so a repeated base row shows only inside an
  # aggregate — and COUNT/SUM/AVG, the three that a repeat changes, are #74's question, asked of every
  # to-many join whoever introduced it. MAX/MIN are exact over repeats.
  # Not for an ordering, though: an ORDER BY term of an aggregating query joins its GROUP BY (#789), so
  # a to-many path there splits every group into one per related value (review of #1002).
  # And `distinct()` cannot undo that split, so in an aggregating query only a semi-join exempts it.
  exempt = semi_join || distinct_rows || instruct.object.distinct
  for row in instruct.row_join
    r = get(reaches, row.alias_b, nothing)
    (r === nothing || r.declared) && continue
    r.cjoin_on && throw(FilterError(_cjoin_on_cardinality_msg(instruct, r)))
    _to_many(row) || continue
    if instruct.aggregate
      (r.ordered && !semi_join) || continue
    elseif exempt
      continue
    end
    msg = _cardinality_msg(instruct, r; ordered = instruct.aggregate)
    throw((r.introducer === :filter && !instruct.aggregate) ? FilterError(msg) : QueryBuildError(msg))
  end
  return nothing
end

# #1002: the column paths a projection names, for a terminal that clears it before building
# (`declared_paths`). Its columns, a function's or an expression's operands, a `When` condition's, a
# window's `PARTITION BY` / `ORDER BY` — the node set `_contains_agg` walks, so a projection `list()`
# declares through cannot be missed here (review of #1002: a `Case`/`When` and a window were). Not a
# subquery's, whose `OuterRef`s evaluate a correlation rather than ask for rows. A literal that is not
# a path declares nothing, since its relation prefix is empty.
function _projected_paths(values)::Vector{String}
  out = String[]
  _collect_projected_paths!(out, values, 0)
  return out
end

_collect_part_paths!(part, out::Vector{String}, depth::Int) = _collect_projected_paths!(out, part, depth)
function _collect_projected_paths!(out::Vector{String}, x, depth::Int)
  depth > 32 && return nothing
  if x isa AbstractString
    occursin("__", x) && push!(out, String(x))
  elseif x isa Pair
    _collect_projected_paths!(out, x.second, depth + 1)
  elseif x isa SQLOrder
    # #1599 layer 5: an ORDER BY term's slot is an `SQLField`, which `_with_field_part_open` has no arm for, so
    # it took the open arm's dynamic call, with no compiled target in a trimmed image (a MySQL `order_by`
    # stopped here, reading the projected paths for its NULL sort key). The same call, at the slot's type.
    _collect_part_paths!(x.field, out, depth + 1)
  elseif x isa SQLField
    _with_field_part_open(_collect_part_paths!, x.field, out, depth + 1)   # #1599: at the member's type
  elseif x isa WindowFunction
    _collect_projected_paths!(out, x.column, depth + 1)
    _collect_projected_paths!(out, x.over.partition_by, depth + 1)
    _collect_projected_paths!(out, x.over.order_by, depth + 1)
  elseif x isa OperObject
    _collect_projected_paths!(out, _oper_column(x), depth + 1)
    rhs = _oper_value_node(x)   # `_is_rhs_expression`'s members that the slot can hold
    rhs isa Union{FExpression,FObject,SubqueryObject,ObjectHandler} && _collect_projected_paths!(out, rhs, depth + 1)
  elseif x isa Union{QObject,QorObject}   # the closed view (#1698 phase 2)
    _collect_projected_paths!(out, _q_nodes(x), depth + 1)
  elseif x isa FObject
    _collect_projected_paths!(out, x.column, depth + 1)
    for v in values(x.kwargs)
      v isa Union{SQLTypeFunction,FExpression} && _collect_projected_paths!(out, v, depth + 1)
    end
  elseif x isa FExpression
    _collect_projected_paths!(out, x.field_name, depth + 1)
    _collect_projected_paths!(out, x.column, depth + 1)
    _collect_projected_paths!(out, x.operand, depth + 1)
  elseif x isa AbstractVector && !(x isa AbstractVector{UInt8})
    for v in x; _collect_projected_paths!(out, v, depth + 1); end
  end
  return nothing
end

_cardinality_relation(r::JoinReach)::String =
  r.kind === :reverse ? "the reverse relation '$(r.path)'" :
  r.kind === :many_to_many ? "the ManyToMany relation '$(r.path)'" :
  "the link '$(r.path)' to a $(r.target) column that is not unique"

# The `Exists(...)` a refusal suggests: concrete for a one-hop reverse relation, whose two columns are
# known; a template otherwise.
_cardinality_exists_hint(r::JoinReach)::String = isempty(r.link) ?
  "Exists(M.$(isempty(r.binding) ? "<Related>" : r.binding).objects.filter(\"<link>\" => OuterRef(\"<column>\"), …))" :
  "Exists(M.$(r.binding).objects.filter(\"$(r.link)\" => OuterRef(\"$(r.outer_column)\"), …))"

# `ordered`: the query aggregates and an `order_by` term reached the join, so what it changes is the
# groups, not the row count. An ordering gets no `distinct()` fix: `distinct()` refuses an ORDER BY term
# outside its projection (review of #1002), so the advice would be a second refusal.
function _cardinality_msg(instruct::SQLInstruction, r::JoinReach; ordered::Bool = false)::String
  base = instruct.object.model.name
  intro = ordered ? :order_by : r.introducer
  what = intro === :filter ? "a filter" :
         intro === :order_by ? "an order_by term" :
         intro === :outer_ref ? "an OuterRef(...) in a subquery" : "a join PormG added"
  effect = ordered ?
    "so its join, which the ordering adds to GROUP BY, splits each group into one per related $(r.target) row" :
    "so its join repeats each $(base) row once per related $(r.target) row"
  fixes = String[]
  if intro === :order_by
    push!(fixes, "Order by one value per $(base) row: compute it over the related rows in a correlated " *
                 "\e[4m\e[32mSubquery(...)\e[0m (e.g. their \e[32mMax\e[0m) and order by that.")
  elseif intro === :outer_ref
    push!(fixes, "Correlate the subquery with a column of the outer row, and reach the related rows inside it.")
  else
    push!(fixes, "Keep each $(base) row once when a related row matches, with a correlated subquery: " *
                 "\e[4m\e[32mfilter($(_cardinality_exists_hint(r)))\e[0m.")
    push!(fixes, "Collapse the repeated rows: add \e[4m\e[32m.distinct()\e[0m.")
  end
  push!(fixes, "If one row per $(r.target) row is what you want, project the path: " *
               "\e[4m\e[32mvalues(…, \"$(r.path)__<column>\")\e[0m.")
  io = IOBuffer()
  print(io, "PormG cardinality check (#1002): ", what, " crosses ", _cardinality_relation(r), ", ", effect,
        ", and the query does not ask for those rows.\n  Fix one of:\n")
  for (i, f) in enumerate(fixes)
    print(io, "    \e[32m", i, ".\e[0m ", f, "\n")
  end
  return String(take!(io))
end

# #992's message, now the `cjoin_on` arm of the one check: the condition as the caller wrote it, and
# the alias whose ON clause holds it — found by the path it names, which only a refusal pays for.
function _cjoin_on_cardinality_msg(instruct::SQLInstruction, r::JoinReach)::String
  q = instruct.object
  alias, written = "?", "\"$(r.path)__…\""
  for (alias_i, written_i) in something(instruct.cjoin_on_written, ())
    # `"<path>"` or `F("<path>")`, as `_each_condition_column` spells it.
    m = match(r"\"([^\"]*)\"", written_i)
    m === nothing && continue
    rel = _relation_prefix(q, String(first(split(m.captures[1], "__@"))))
    if rel == r.key || startswith(rel, r.key * "__")
      alias, written = alias_i, written_i
      break
    end
  end
  return string(
    "\e[4m\e[31m", written, "\e[0m in the ON clause of cjoin_on alias \e[4m\e[31m", alias, "\e[0m crosses ",
    _cardinality_relation(r), ". PormG joins a path a cjoin_on condition names onto the base row, and ",
    "that join ", r.repeats ? "repeats each base row once per related '$(r.target)' row, and " : "",
    "can drop it when there is none.\n  To match on the existence of a related row, correlate a subquery over it: ",
    "\e[4m\e[32mExists(M.<Related>.objects.filter(\"<link>\" => OuterRef(\"<column>\"), …))\e[0m. ",
    "If the predicate was never about ", alias, ", pass that \e[4m\e[32mExists(...)\e[0m to ",
    "\e[4m\e[32m.filter(...)\e[0m instead — a to-many path there is refused the same way (#992, #1002).")
end

# #74 fan-out guard ------------------------------------------------------------------------------
# A to-many join (reverse FK / many-to-many) repeats base-table rows, so COUNT/SUM/AVG over a column
# from a row-multiplied table silently inflates the result. We refuse those at build time rather than
# return a confidently-wrong number. The legitimate case — aggregating the to-many table's OWN column
# (the sole many-side) — is preserved. MAX/MIN are immune; `distinct=true` is an explicit opt-in.
function _check_aggregate_fanout(instruct::SQLInstruction)
  _lazy_isempty(instruct.agg_sources) && return nothing
  # Derive the many-side aliases from the *deduped* row_join. A join can be built more than once
  # (e.g. _cache_join pre-builds a filter join, then it is built again for real); _insert_join keeps
  # only one entry, so deriving here counts each actual to-many join exactly once.
  any(_to_many, instruct.row_join) || return nothing
  many = Set{String}()
  # A ManyToMany is two rows and one repetition: its link row repeats the base row, and a link row has one related row. So
  # `repeats` holds the link row for it, and a ManyToMany and the reverse key of its link table count once, whichever came first.
  # When the link's key names a column that is not unique, a link row can have several related rows (`loose`). They repeat the
  # link row and every other relation behind it, so only their own columns can be aggregated.
  repeats, loose = Set{String}(), Set{String}()
  cjoin_on_many = String[]   # #174: the to-many aliases that are `cjoin_on` rows, for the message
  for r in instruct.row_join
    _to_many(r) || continue
    push!(many, r.alias_b)
    r isa AnchorlessJoin && push!(cjoin_on_many, r.alias_b)
    reach = r isa ModelJoin && instruct.join_reaches !== nothing ? get(instruct.join_reaches, r.alias_b, nothing) : nothing
    if reach !== nothing && reach.many_to_many
      push!(repeats, r.alias_a)
      push!(many, r.alias_a)
      reach.one_per_link || push!(loose, r.alias_b)
    else
      push!(repeats, r.alias_b)
    end
  end
  n = length(repeats)
  for a in instruct.agg_sources::Vector{AggSource}
    a.distinct && continue
    ambiguous = a.alias == "\0AMBIGUOUS"
    # Safe only when the aggregate reads a column of the one relation that repeats, and nothing repeats that relation.
    (!ambiguous && n == 1 && a.alias in many && all(==(a.alias), loose)) && continue
    throw(QueryBuildError(_fanout_error_msg(a, many, ambiguous; cjoin_on_many = cjoin_on_many)))
  end
  return nothing
end

function _fanout_error_msg(a, many, ambiguous::Bool; cjoin_on_many::Vector{String} = String[])
  paths = join(sort!(collect(many)), ", ")
  reason = ambiguous ?
    "the aggregated expression spans more than one source, so it cannot be proven safe under a row-multiplying (to-many) join" :
    "it aggregates a column from a table that a to-many join row-multiplies"
  string(
    "PormG fan-out guard (#74): the aggregate \e[4m\e[31m", a.label, "\e[0m is inflated because ", reason, ".\n",
    "  A to-many join (reverse foreign key, many-to-many, or a cjoin_on not proven to-one) repeats base-table rows, so ", a.func,
    " would count/sum each base row once per related row.\n",
    "  To-many table alias(es) in this query: \e[33m", paths, "\e[0m.\n",
    "  Fix one of:\n",
    "    \e[32m1.\e[0m Aggregate the RELATED table's own column instead (e.g. count related rows: Count(\"reverse_relation__id\")).\n",
    "    \e[32m2.\e[0m Pass \e[32mdistinct=true\e[0m to the aggregate if de-duplicated counting is what you want.\n",
    "    \e[32m3.\e[0m Compute the aggregate in a correlated \e[32mSubquery(...)\e[0m projected in values() " *
    "(correlate the inner query with \e[32mOuterRef(...)\e[0m) so the base rows are not multiplied.\n",
    _fanout_cjoin_on_hint(cjoin_on_many))
end

# #174: a `cjoin_on` alias is to-many when its ON clause does not PROVE it to-one, which may be news to
# a caller whose data is one-to-one. Say what the proof is. Names aliases only — never a value.
function _fanout_cjoin_on_hint(aliases::Vector{String})::String
  isempty(aliases) && return ""
  names = join(("\e[33m\"" * a * "\"\e[0m" for a in sort(aliases)), ", ")
  return string(
    "  The cjoin_on alias(es) ", names, " count as to-many because their ON clause does not prove at most one ",
    "match per base row. It does when top-level conditions (not inside Qor) equate, with one value per base row, ",
    "the target's primary key, a \e[32munique = true\e[0m column, or every column of a plain ",
    "\e[32mUniqueConstraint\e[0m — e.g. \e[32mJoined(\"<alias>\", \"<key>\") == F(\"<column>\")\e[0m (#174).\n")
end

# #194 grouped-correlation guard -------------------------------------------------------------------
# A correlated Subquery/Exists projected in a query that AGGREGATES is only meaningful when the outer
# column it correlates on has one value per output row. When it does not, the query does not say
# which row of the group to correlate against: EXPLICIT INTENT (#1167), refused on every engine with
# the fixes that say it. Left to the engines, one raised (PostgreSQL 16: "subquery uses ungrouped
# column ... from outer query") and another picked an arbitrary row of each group and returned a
# plausible-looking wrong number (SQLite 3.45). Same fail-loud stance as the #74 guard above.
#
# WHY IT RUNS AT THE END OF build() and not where the old #194 warn sat (end of get_select_query):
# `get_order_query` pushes into `instruct.group` too, for an ORDER BY term the projection does not
# contain. So
#     values("nationality", "n" => Count("driverid"), "s" => Subquery(<correlates on surname>))
#     order_by("surname")
# emits `GROUP BY 1, "Tb"."surname"` — the correlation IS grouped, reached only through order_by.
# Guarding at the select site refuses that query. `test_alignment_sqlite.jl` pins it.
#
# It deliberately does NOT require a non-empty group set. A whole-table aggregate
# (`values("n" => Count(...), "s" => Subquery(...))`) renders with no GROUP BY at all and is the most
# broken shape of the lot — PostgreSQL rejects it outright (measured) — yet the old warn, which
# tested `!isempty(group)`, never fired on it.
#
# WHICH refs it checks (#932): the recorder keeps every rendered OuterRef with the phase of the clause
# it was evaluated in, and only those read AFTER grouping need a grouped column. It used to decide by
# which render entry point the subquery reached — a different question that agreed most of the time,
# and each disagreement had become a patch (#194's projected arms, #926's split, its HAVING fix).
function _check_grouped_correlation(instruct::SQLInstruction)
  instruct.aggregate || return nothing        # no aggregate ⇒ one output row per input row ⇒ safe
  _lazy_isempty(instruct.outer_refs) && return nothing
  grouped = _grouped_expressions(instruct)
  for c in instruct.outer_refs::Vector{CorrelatedRef}
    c.phase === :row && continue              # WHERE, ON, an aggregate's argument: before GROUP BY
    c.group_key && continue                   # inside an expression grouped whole: evaluated per row
    c.expr in grouped && continue             # the correlated column is grouped
    throw(QueryBuildError(_ungrouped_correlation_error_msg(c, grouped)))
  end
  return nothing
end

# `instruct.group` is a MIXED vector, and this is the whole reason the guard needs a derivation step
# rather than a direct membership test:
#   - get_select_query pushes a POSITIONAL INDEX into `object.values` ("1", "2", …)
#   - get_order_query pushes an ALREADY RENDERED expression (`"Tb"."surname"`)
# Resolving the index through `instruct.select[i].field` puts both kinds into the same vocabulary the
# recorder stores — rendered SQL — so no semantic bookkeeping is needed on either side.
#
# WHY THE TWO SIDES AGREE, precisely — they do NOT come from one function, and assuming they do is
# how this would rot. A group entry is rendered by `_get_select_query(::String, …)`; the recorder's
# `expr` by `_get_filter_query(::String, …)`. Those are different methods with different heads (the
# select arm has a `"*"` fast path and a `memo_field!` write; the filter arm peels `__@` transforms),
# but they share the resolution tail, and the `as` kwarg that appears to separate them is never read
# in `_build_row_join`. Join-alias numbering matches for a `__` path in either render order because
# `_build_row_join` memoizes on `row_path`. Measured: a joined path and a `__@`-transform column both
# compare equal from the two sides. If the two String arms ever diverge in the tail, this guard gets
# false positives — pin it with a test there rather than widening the comparison here.
#
# `all(isdigit, g)` distinguishes the two: the order_by push only happens on its `!found_in_select`
# branch, where `field` is a resolved expression and always carries a non-digit. If that branch ever
# changes to push the degraded bare alias instead, a one-character alias could collide here.
function _grouped_expressions(instruct::SQLInstruction)::Vector{String}
  out = String[]
  for g in instruct.group
    if !isempty(g) && all(isdigit, g)
      i = parse(Int, g)
      (1 <= i <= length(instruct.select) && isassigned(instruct.select, i)) || continue
      push!(out, _field_part_text(instruct.select[i].field))
    else
      push!(out, g)
    end
  end
  return out
end

# The actionable lines name `c.column`, never `c.ref` or a rendered expression. The two differ for
# `OuterRef("pk")`, where `ref` is the literal "pk" and `column` is the resolved key name — and "add
# \"pk\" to values(...)" is not merely unhelpful, it is a second error (`UnknownFieldError`: there is
# no column named `pk`). Same rule the #76 DISTINCT throw states in `get_order_query`: a diagnosis
# line may carry an internal name, a *fix* line must be something the user can paste back. That is
# also why fix 2 does not echo the `Grouped by:` expressions — those are rendered SQL
# (`"Tb"."nationality"`), which is not valid `OuterRef(...)` input.
function _ungrouped_correlation_error_msg(c::CorrelatedRef, grouped::Vector{String})
  groups = isempty(grouped) ?
    "(none — this query aggregates the whole table into a single row)" :
    join(grouped, ", ")
  string(
    "PormG grouped-correlation guard (#194): the projected correlated column \e[4m\e[31m", c.label,
    "\e[0m correlates on \e[4m\e[31m", c.column, "\e[0m, which this query does not GROUP BY.\n",
    "  The outer query aggregates, so each output row stands for many input rows and ", c.column,
    " has no single value to correlate against: the query does not say which row of the group it means, ",
    "so PormG refuses it rather than pick one.\n",
    "  Grouped by: \e[33m", groups, "\e[0m.\n",
    "  Correlated on: \e[33m", c.expr, "\e[0m.\n",
    "  Fix one of:\n",
    "    \e[32m1.\e[0m Project the correlated column so it joins the group set — add \e[32m\"", c.column,
    "\"\e[0m to \e[32mvalues(...)\e[0m. This is needed even when the query already groups by the ",
    "primary key: PormG does not infer functional dependency on a grouped key, so name the column.\n",
    "    \e[32m2.\e[0m Correlate on a column the query already groups by — change \e[32mOuterRef(\"",
    c.ref, "\")\e[0m to name one of them.\n",
    "    \e[32m3.\e[0m Drop the outer aggregate: a scalar \e[32mSubquery(...)\e[0m already returns one ",
    "value per outer row and needs no outer GROUP BY — that is the fan-out-safe #92 shape.\n")
end

# #798 mixed-grouping guard -----------------------------------------------------------------------
# A MIXED term is a column expression with an aggregate inside it: `F("raceid") + Sum("points")`,
# `Coalesce("raceid", Sum(…))`, a `Case` whose condition reads a column and whose branch aggregates,
# or a window term of that shape (`partition_by = [F("raceid") + Sum("points")]`). It is computed once
# per group, so every column it reads OUTSIDE its aggregate calls must have one value per group.
# Nothing grouped them: the projection loop leaves an aggregate-bearing projection out of GROUP BY
# whole, and `_build_over_clause` leaves a mixed OVER term out whole (#789 — grouping `SUM(…)` is an
# error on both engines). The query then did not say which of a group's values the term reads:
# EXPLICIT INTENT (#1167), refused on every engine. Left to the engines, one raised `GroupingError` and
# another answered with an arbitrary row's value per group — the #776/#789 silent failure mode again.
#
# Refused rather than grouped (maintainer's call on #798, the "less magic" side of the design stance):
# Django walks into the term and groups what it finds, which picks the grouping granularity for the
# user. Refusing names the column and the two fixes, and a term whose columns ARE grouped still builds.
#
# A window's PLAIN argument is the same read (#809): `LAG("Tb"."raceid") OVER (…)` beside a `SUM` is
# computed per group, and neither #789 (OVER terms only) nor the projection loop groups `raceid`.
# Refused too — the maintainer's call on #809, where Django agrees for once: `Window.get_group_by_cols`
# groups the partition and order terms, never the source expression.
#
# It runs beside #194, at the end of `build()`, for #194's reason: `get_order_query` and
# `_group_window_terms!` extend GROUP BY after the projection loop, so only the end sees the final set.
# The one render it performs — a leaf's BASE column, to compare against that set — binds nothing and
# re-resolves a path the mixed term's own render already resolved, so the join memo adds no join.
# A transformed leaf is never rendered whole — `date__@yyyy_q` binds nine values, and PostgreSQL's
# `$N` counter cannot be rewound — and that holds for a `Joined("d", "seen__@year")` handle too, whose
# base is peeled to `Joined("d", "seen")`. A transform is matched structurally instead: by its path
# key (rule 2 in `_mixed_leaf_grouped`), or, where the transform already arrives built inside a
# function argument (`Concat("born__@year", …)` holds `EXTRACT(born)`), by `_mixed_node_signature`
# against the grouped projections' nodes. A transform that BINDS (`@yyyy_q`) and is matched this way
# still fails on PostgreSQL, whose two copies carry different `$N` — loudly, at execution, as it did
# before; SQLite reads it correctly. Refusing it would break a correct SQLite query to make the
# engines agree on an error, so it is left as it was.
#
# Like #194, PormG does not infer functional dependency on a grouped primary key (less magic): an
# engine may accept `values("resultid", "x" => F("raceid") + Sum(…))` from the key alone, but PormG
# asks the query to name the column it groups by, on every engine. Relaxing that later would only
# widen what is accepted.
function _check_mixed_grouping(instruct::SQLInstruction)
  instruct.aggregate || return nothing
  projections = instruct.object.values
  grouped_positions = Set{Int}()
  for g in instruct.group
    (!isempty(g) && all(isdigit, g)) && push!(grouped_positions, parse(Int, g))
  end
  grouped_keys = Set{String}()
  grouped_nodes = Set{String}()
  for i in grouped_positions
    1 <= i <= length(projections) || continue
    key = _grouped_projection_key(projections[i])
    key === nothing || push!(grouped_keys, key)
    sig = projections[i] isa SQLTypeField ? _mixed_node_signature(projections[i].field) : nothing
    sig === nothing || push!(grouped_nodes, sig)
  end
  covered = grouped_nodes
  grouped_text = nothing   # rendered lazily: most mixed terms read a column that is projected as-is
  for (i, v) in enumerate(projections)
    i in grouped_positions && continue
    v isa SQLTypeField || continue
    v.field isa Union{SQLTypeFunction,SQLTypeF} || continue
    _each_bare_column(v.field, instruct, ""; covered) do clause, leaf
      grouped_text === nothing && (grouped_text = Set(_grouped_expressions(instruct)))
      _mixed_leaf_grouped(leaf, grouped_keys, grouped_text, instruct) && return nothing
      throw(QueryBuildError(_ungrouped_mixed_error_msg(_projection_output_name(v), clause, leaf,
                                                       _grouped_expressions(instruct))))
    end
  end
  # #1115: an order_by term holding an aggregate or a window is left out of GROUP BY whole too, so
  # the columns it reads outside its aggregate (or as a window's argument, #809) are held to the same
  # rule. Before #1115 such a term was pushed into GROUP BY whole and both engines refused the
  # statement; without this, SQLite would sort by an arbitrary row's value. `get_order_query`
  # recorded exactly the terms it left out, so this does not restate its test — and a term that
  # resolved to a projection alias is not among them, because its expression never reaches the
  # statement. A pure aggregate reads nothing outside it and passes.
  for term in something(instruct.ungrouped_order_terms, ())
    _each_bare_column(term.field, instruct, ""; covered) do clause, leaf
      grouped_text === nothing && (grouped_text = Set(_grouped_expressions(instruct)))
      _mixed_leaf_grouped(leaf, grouped_keys, grouped_text, instruct) && return nothing
      throw(QueryBuildError(_ungrouped_mixed_error_msg(term._as, clause, leaf,
                                                       _grouped_expressions(instruct);
                                                       subject = "order_by term")))
    end
  end
  return nothing
end

# The path key a leaf is matched on: the path as written, `@` kept. It used to fold `__@` into `__`
# so a `"born__@year"` leaf matched the `_as` a `values("born__@year")` projection carries
# (`"born__year"`) — which made it match the plain path `"born__year"` too, the related column when
# `born` is a foreign key: `values("raceid__@year", "x" => F("raceid__year") + Sum(…))` passed as
# grouped and read an ungrouped `"Tb_1"."year"` (#1004). The projection side now keys by its memo
# name, which keeps the `@` too, so the two spellings match each other and nothing else.
_mixed_path_key(path::AbstractString)::String = String(path)

# The keys of the three namespaces a leaf can live in, kept apart so a `Joined("d", "seen")` and a
# ForeignKey path `"d__seen"` can never match each other.
_joined_path_key(alias::AbstractString, path::AbstractString)::String =
  string("joined:", alias, "__", _mixed_path_key(path))
_cte_path_key(name::AbstractString, path::AbstractString)::String =
  string("cte:", name, "__", _mixed_path_key(path))

# The path a GROUPED projection groups, when it is a column or a transform of one — what rule 2 and
# the render-free half of rule 1 match against. `nothing` for anything else (a grouped `F` arithmetic
# projection is still compared by rendered text).
function _grouped_projection_key(v)::Union{Nothing,String}
  v isa SQLTypeField || return nothing
  f = v.field
  f isa AbstractString && return _mixed_path_key(f)
  f isa JoinedReference && return _joined_path_key(f.alias, f.path)
  f isa CTEReference && return _cte_path_key(f.name, f.path)
  f isa FExpression && f.operation === nothing && f.field_name isa AbstractString &&
    return _mixed_path_key(f.field_name)
  # `values("born__@year")` arrives as `SQLField(EXTRACT(born), _as = "born__year")` with the memo
  # name `"born__@year"`, and `values(Joined("d", "seen__@year"))` as `SQLField(EXTRACT(Joined("d",
  # "seen")))` named `"d__seen__@year"`. Keyed by the memo name, which keeps the `@` (#1004).
  if f isa FObject && !f.aggregate && v isa SQLField && _is_transform_term(v)
    return _reads_joined(f) ? string("joined:", memo_name(v)) : memo_name(v)
  end
  return nothing
end

# Does a built transform read a joined-copy column? A composite label (`@yyyy_q`) nests it several
# calls deep, so the whole node is searched, not only its `column`.
function _reads_joined(x, depth::Int = 0)::Bool
  depth > 32 && return false
  x isa JoinedReference && return true
  x isa AbstractVector && return any(v -> _reads_joined(v, depth + 1), x)
  x isa SQLTypeField && return _reads_joined(x.field, depth + 1)
  x isa FObject && return _reads_joined(x.column, depth + 1) ||
                          any(v -> _reads_joined(v, depth + 1), values(x.kwargs))
  return false
end

# A structural fingerprint of a node, so a grouped projection reused inside a mixed term is
# recognised: `values("rp" => F("raceid") * F("points"), "x" => Coalesce(F("raceid") * F("points"),
# Sum(…)))` groups the first and reads it whole in the second. It is also how a transform that
# arrives already BUILT is matched: a `"born__@year"` argument inside `Concat`/`Lower`/… is
# `EXTRACT(born)` by the time the projection list holds it, exactly the node a grouped
# `values("born__@year")` holds. A fingerprint, never `==`: on `F` and condition nodes `==` BUILDS a
# predicate (#541). Both sides are read against the same model, so an `F` operand `String` has the
# same path-or-literal reading in each. `nothing` for anything else — aggregates, windows,
# subqueries, handles it cannot describe — and such a node is simply not matched (over-refusal, never
# a wrong accept): a covered node therefore reads exactly the columns of the grouped one.
#
# #1599 layer 5: the fingerprint is a `String`, built so that two are equal exactly when the nested tuples it used to be
# were (each leaf length-prefixed, each node `tag(…)`): stored in and looked up from a `Set{String}`. As tuples of
# whatever types the parts had, `push!`/`in` on the `Set{Any}` hashed and compared each tuple type at run time, which a
# trimmed image had no code for (the trimmed `values("year", "n" => Count(…))` stopped at
# `push!(::Set{Any}, ::Tuple{Symbol,String})`). `x` is unspecialized, so the recursion over the untyped slots
# (`x.field`, `x.column`, an option) is one method with one specialization, each call static.
_sig_leaf(s::AbstractString) = string(ncodeunits(s), ':', s)
function _sig_node(tag::String, parts::Vector{String})
  io = IOBuffer()
  print(io, tag, '(')
  for (i, p) in enumerate(parts)
    i > 1 && print(io, ',')
    print(io, p)
  end
  print(io, ')')
  return String(take!(io))
end
function _mixed_node_signature(@nospecialize(x), depth::Int = 0)::Union{Nothing,String}
  depth > 32 && return nothing
  _is_aggregate_call(x) && return nothing   # a grouped projection never holds one
  x isa String && return _sig_node("path", [_sig_leaf(x)])
  x isa AbstractString && return _sig_node("path", [_sig_leaf(String(x)::String)])
  x isa JoinedReference && return _sig_node("joined_ref", [_sig_leaf(x.alias), _sig_leaf(x.path)])
  x isa CTEReference && return _sig_node("cte_ref", [_sig_leaf(x.name), _sig_leaf(x.path)])
  # The concrete text and field types (the only subtypes of `SQLTypeText`/`SQLTypeField`): a field read at the abstract
  # type is a run-time read (#1599 layer 5).
  x isa SQLText && return _sig_node("value", [_sig_leaf(repr(x.field))])
  x isa SQLField && return _mixed_node_signature(x.field, depth + 1)
  x isa Union{Number,Symbol,Nothing,Missing} && return _sig_node("literal", [_sig_leaf(repr(x))])
  if x isa AbstractVector
    # Each element at the list's concrete type, in this method (a helper specialized per list type and re-entered from
    # here would be widened in the recursion); any other list behind `@noinline`.
    parts = String[]
    if x isa Vector{Any}
      for v in x; (p = _mixed_node_signature(v, depth + 1)) === nothing && return nothing; push!(parts, p); end
    elseif x isa Vector{String}
      for v in x; (p = _mixed_node_signature(v, depth + 1)) === nothing && return nothing; push!(parts, p); end
    elseif x isa Vector{FObject}
      for v in x; (p = _mixed_node_signature(v, depth + 1)) === nothing && return nothing; push!(parts, p); end
    else
      _mixed_node_signatures_other!(parts, x, depth + 1) || return nothing
    end
    return _sig_node("list", parts)
  end
  if x isa FObject
    col = _mixed_node_signature(x.column, depth + 1)
    col === nothing && return nothing
    parts = String[_sig_leaf(x.function_name), col]
    for k in sort!(collect(keys(x.kwargs)))
      s = _mixed_node_signature(x.kwargs[k], depth + 1)
      s === nothing && return nothing
      push!(parts, _sig_node("kw", [_sig_leaf(k), s]))
    end
    return _sig_node("fn", parts)
  end
  if x isa FExpression
    l = _mixed_node_signature(x.field_name, depth + 1)
    r = _mixed_node_signature(x.operand, depth + 1)
    (l === nothing || r === nothing) && return nothing
    return _sig_node("f", [_sig_leaf(x.operation === nothing ? "" : x.operation), l, r])
  end
  if x isa OperObject
    l = _mixed_node_signature(_oper_column(x), depth + 1)
    r = with_oper_value(_mixed_node_signature, x, depth + 1)::Union{Nothing,String}
    (l === nothing || r === nothing) && return nothing
    return _sig_node("op", [_sig_leaf(x.operator), l, r])
  end
  if x isa Union{QObject,QorObject}
    inner = _mixed_node_signature(_q_nodes(x), depth + 1)   # the closed view (#1698 phase 2)
    return inner === nothing ? nothing : _sig_node(x isa QObject ? "q" : "qor", [inner])
  end
  return nothing
end

# Each element's signature of a list of no type `_mixed_node_signature` walks, or `false` when one has none (#1599 layer 5).
@noinline function _mixed_node_signatures_other!(parts::Vector{String}, @nospecialize(x::AbstractVector), depth::Int)::Bool
  for v in x
    p = _mixed_node_signature(v, depth)
    p === nothing && return false
    push!(parts, p)
  end
  return true
end

# One column a mixed term reads outside its aggregate calls:
#   - `base`: what grouping it would group — a path with any `__@` transform peeled, or a CTE /
#     joined-copy handle, peeled the same way. Rule 1 RENDERS it, so it must never carry a transform.
#   - `base_key` / `key`: the path keys of the base and of the transform (`nothing` without one).
#   - `spelled`: what the user wrote, as Julia source — the message's fix lines paste it back.
function _mixed_leaf(path::AbstractString)
  base = String(first(split(path, "__@")))
  (base = base, base_key = base, spelled = repr(String(path)),
   key = occursin("__@", path) ? _mixed_path_key(path) : nothing)
end
function _mixed_leaf(ref::JoinedReference)
  base = String(first(split(ref.path, "__@")))
  (base = JoinedReference(ref.alias, base, false), base_key = _joined_path_key(ref.alias, base),
   spelled = string("Joined(\"", ref.alias, "\", \"", ref.path, "\")"),
   key = occursin("__@", ref.path) ? _joined_path_key(ref.alias, ref.path) : nothing)
end
# A CTE handle cannot carry `__@` here: `_cte_join_path` refuses it in the projection's own render.
_mixed_leaf(ref::CTEReference) =
  (base = ref, base_key = _cte_path_key(ref.name, ref.path),
   spelled = string("CTE(\"", ref.name, "\", \"", ref.path, "\")"), key = nothing)

# A leaf is grouped when (1) its base column is — then any expression over it has one value per
# group — or (2) the transform it applies is itself a grouped projection. Rule 1 compares path keys
# first and falls back to the rendered text, which covers grouping reached through `order_by` or a
# #789 window term.
function _mixed_leaf_grouped(leaf, grouped_keys::Set{String}, grouped_text::Set{String},
                             instruct::SQLInstruction)::Bool
  leaf.key !== nothing && leaf.key in grouped_keys && return true
  leaf.base_key in grouped_keys && return true
  return string(_get_filter_query(leaf.base, instruct)) in grouped_text
end

# Call `f(clause, leaf)` for each column `node` reads OUTSIDE an aggregate call. The arms mirror how
# each node RENDERS, because the question is which text ends up bare in the statement:
#   - a `String` is a path wherever a function or `F` argument holds one; a `String` in a keyword slot
#     is not (a `When`'s `then`/`else` binds it as a value), so only `SQLType` kwargs are entered;
#   - an `F` operand `String` is a path only by the renderer's own test (`_set_update_query_operand`);
#   - a condition's column naming a projection ALIAS (#722) is not a column — that projection is
#     grouped, aggregated, a window, or checked on its own turn;
#   - a window's OVER terms are entered only when they hold an aggregate — a plain PARTITION BY/ORDER BY
#     term is grouped by #789 — but its argument and `default` always are (#809);
#   - `OuterRef` is constant per inner row (#194 owns the outer side), a subquery aggregates in its
#     own statement, and `Value`/literals read no column.
# `clause` names where the leaf sits, for the message. `covered` holds the grouped projections' fingerprints: a function
# or `F` node whose fingerprint is one of them is itself grouped (see `_mixed_node_signature`), and nothing inside it is
# then visited.
# Depth cap as in `_contains_agg`.
# #1599 layer 5: `covered` is the set of the grouped projections' fingerprints, or `nothing` for none, rather than a
# closure, and the walk is one positional method over the node unspecialized and specialized on `f`. Re-entered with an
# untyped node, a keyword call per node type, and with another closure (`cover = _ -> false`) a call inference treats
# as recursion and limits: the trimmed `values("year", "n" => Count(…))` stopped at its keyword call.
_each_bare_column(f::F, @nospecialize(node), instruc::SQLInstruction, clause::String, depth::Int = 0;
                  covered::Union{Nothing,Set{String}} = nothing) where {F} =
  _each_bare_column_at(f, node, instruc, clause, depth, covered)
# Whether `node` is itself a grouped projection: its fingerprint is one of the grouped ones.
_bare_covered(covered::Union{Nothing,Set{String}}, @nospecialize(node))::Bool =
  covered !== nothing && !isempty(covered) && _mixed_node_signature(node) in covered
function _each_bare_column_at(f::F, @nospecialize(node), instruc::SQLInstruction, clause::String, depth::Int,
                              covered::Union{Nothing,Set{String}}) where {F}
  depth > 32 && return nothing
  if node isa String
    f(clause, _mixed_leaf(node))
  elseif node isa CTEReference
    f(clause, _mixed_leaf(node))
  elseif node isa JoinedReference
    f(clause, _mixed_leaf(node))
  elseif node isa AbstractString
    f(clause, _mixed_leaf(String(node)))
  elseif node isa AbstractVector
    if node isa Vector{Any}
      for x in node; _each_bare_column_at(f, x, instruc, clause, depth + 1, covered); end
    elseif node isa Vector{String}
      for x in node; _each_bare_column_at(f, x, instruc, clause, depth + 1, covered); end
    elseif node isa Vector{FObject}
      for x in node; _each_bare_column_at(f, x, instruc, clause, depth + 1, covered); end
    else
      for x in node; _each_bare_column_at(f, x, instruc, clause, depth + 1, covered); end
    end
  elseif _is_aggregate_call(node)
    return nothing
  elseif node isa WindowFunction
    # An OVER term only when it holds an aggregate: a plain one is grouped by #789. Resolved, so an
    # aggregate reached through an alias (#722) counts.
    for term in node.over.partition_by
      _resolved_contains_agg(term, instruc) && _each_bare_column_at(f, term, instruc, "PARTITION BY", depth + 1, covered)
    end
    for term in node.over.order_by
      t = term isa SQLTypeOrder ? with_order_term(_order_term_field, term) : term   # #1599 slice C
      _resolved_contains_agg(t, instruc) && _each_bare_column_at(f, t, instruc, "ORDER BY", depth + 1, covered)
    end
    # The argument always (#809): nothing groups a plain one — `LAG("Tb"."raceid")` beside a `SUM` reads
    # `raceid` once per group exactly as `raceid + SUM(…)` does. `Rank()` and its kin carry none.
    node.column !== nothing && _each_bare_column_at(f, node.column, instruc, "argument", depth + 1, covered)
    for (k, v) in node.kwargs   # `Lag`/`Lead`'s `default`, which renders beside the argument
      v isa SQLType && _each_bare_column_at(f, v, instruc, k == "default" ? "default" : "argument", depth + 1, covered)
    end
  elseif node isa FObject
    _bare_covered(covered, node) && return nothing
    _each_bare_column_at(f, node.column, instruc, clause, depth + 1, covered)
    for v in values(node.kwargs)
      v isa SQLType && _each_bare_column_at(f, v, instruc, clause, depth + 1, covered)
    end
  elseif node isa FExpression
    _bare_covered(covered, node) && return nothing
    node.field_name isa Integer || _each_bare_column_at(f, node.field_name, instruc, clause, depth + 1, covered)
    op = node.operand
    if op isa AbstractString
      (occursin("__", op) || op in instruc.object.model.field_names) && f(clause, _mixed_leaf(String(op)))
    elseif op isa Union{FExpression,SQLTypeFunction,CTEReference,JoinedReference}
      _each_bare_column_at(f, op, instruc, clause, depth + 1, covered)
    end
  elseif node isa SQLField   # the only subtype of `SQLTypeField`: its field read at its type (#1599 layer 5)
    _each_bare_column_at(f, node.field, instruc, clause, depth + 1, covered)
  elseif node isa SQLOrder   # likewise the only subtype of `SQLTypeOrder`
    _each_bare_column_at(f, with_order_term(_order_term_field, node), instruc, clause, depth + 1, covered)   # #1599 slice C
  elseif node isa OperObject
    # A condition's column is never matched structurally: a transformed one
    # (`When("born__@year__@gt" => …)`) arrives as `SQLField(EXTRACT(born), …)`, but the #352 sargable
    # rewrite renders it as `"Tb"."born" >= ?`, so a grouped `born__@year` does not cover it. Its base
    # column is yielded with no path key, and only a grouped `born` does.
    col = _oper_column(node)
    _alias_filter_key(col, instruc) === nothing && _each_bare_column_at(f, col, instruc, clause, depth + 1, nothing)
    rhs = _oper_value_node(node)
    rhs isa Union{FExpression,FObject,WindowFunction,CTEReference,JoinedReference} &&
      _each_bare_column_at(f, rhs, instruc, clause, depth + 1, covered)
  elseif node isa Union{QObject,QorObject}   # the closed view (#1698 phase 2)
    _each_bare_column_at(f, _q_nodes(node), instruc, clause, depth + 1, covered)
  end
  return nothing
end

# Same shape and rules as `_ungrouped_correlation_error_msg`: the fix lines name what the user
# wrote (`leaf.spelled`), never rendered SQL; the `Grouped by:` line is diagnosis and may carry it.
# `subject` is `"order_by term"` for #1115's order-term walk; `label` is then the term's `_as`.
function _ungrouped_mixed_error_msg(label, clause::String, leaf, grouped::Vector{String};
                                    subject::String = "projection")
  where_ = clause == "" ? "in its expression" :
           clause == "argument" ? "in its window function's argument" :
           clause == "default" ? "in its window function's default" :
           string("in its window's ", clause, " term")
  groups = isempty(grouped) ?
    "(none — this query aggregates the whole table into a single row)" :
    join(grouped, ", ")
  string(
    "PormG mixed-grouping guard (#798): the ", subject, " \e[4m\e[31m", label, "\e[0m reads the column ",
    "\e[4m\e[31m", leaf.spelled, "\e[0m outside an aggregate (", where_, "), and this query does not ",
    "GROUP BY it.\n",
    "  This query aggregates, so the ", subject, " is computed once per group — beside an aggregate, ",
    "or over one inside a window — and ", leaf.spelled, " has no single value in a group: the query ",
    "does not say which one it means, so PormG refuses it rather than pick one, or group a column you ",
    "did not ask to group.\n",
    "  Grouped by: \e[33m", groups, "\e[0m.\n",
    "  Fix one of:\n",
    "    \e[32m1.\e[0m Project the column so it joins the group set — add \e[32m", leaf.spelled,
    "\e[0m to \e[32mvalues(...)\e[0m. PormG does not infer functional dependency on a grouped ",
    "primary key, so this is needed even then.\n",
    "    \e[32m2.\e[0m Aggregate it inside the expression — e.g. \e[32mMax(", leaf.spelled,
    ")\e[0m where the column stands, if one value per group is what you mean.\n")
end
