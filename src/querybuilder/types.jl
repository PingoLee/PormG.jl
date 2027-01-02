# The parameter collectors (#1698): defined here, ahead of the two `parameters` slots that name them
# (`InstructionObject`, `SQLObjectQuery`). Their verbs and the bucket strategy are in `parameters.jl`.
# PostgreSQL: numbered `$N` markers, one linear vector.
mutable struct PgParameterizedQuery <: PormGPostgresParam
  sql::String
  parameters::Union{AbstractVector,Tuple}
  parameter_count::Int

  PgParameterizedQuery(sql::String, parameters::Union{AbstractVector,Tuple}, parameter_count::Int) = new(sql, parameters, parameter_count)
end
# SQLite and MySQL: positional `?` markers, collected per clause (`parameters.jl`, *Contextual Bucket
# Strategy*).
for (T, S) in ((:SQLiteParameterizedQuery, :PormGSQLiteParam), (:MySQLParameterizedQuery, :PormGMySQLParam))
@eval mutable struct $T <: $S
  sql::String
  # Separate buckets for each SQL section — one per clause that can carry a `?`, in no particular
  # order here; `_BUCKET_ORDER` below is the clause order and the only list that must match the
  # statement text.
  cte_params::Vector{Any}
  select_params::Vector{Any}
  update_params::Vector{Any}
  join_params::Vector{Any}
  where_params::Vector{Any}
  # #587: GROUP BY and ORDER BY had no bucket, so an ordering expression that binds — the
  # `@yyyy_q` / `@yyyy_quad` labels expand to a CONCAT/CASE with nine operands — was filed under
  # `:join`, which flattens BEFORE `:where` while its text renders AFTER it. Every other parameter
  # in the statement shifted by the size of the expression, the counts still agreed, and SQLite
  # returned the wrong rows without an error. `:group` exists because `get_order_query` copies an
  # unprojected ordering expression into GROUP BY verbatim, `?` and all, and GROUP BY prints
  # BEFORE HAVING — so the same values are needed twice, in two clause positions.
  group_params::Vector{Any}
  having_params::Vector{Any}
  order_params::Vector{Any}
  # #46: LIMIT and OFFSET, bound like every other user value. Last, because their text is: the only
  # thing printed after them is the `FOR UPDATE` lock clause, which binds nothing.
  limit_params::Vector{Any}
  # Active bucket selector
  current_context::Symbol

  function $T(sql::String="", current_context::Symbol=:where)
    new(sql, Any[], Any[], Any[], Any[], Any[], Any[], Any[], Any[], Any[], current_context)
  end
end
end
const _BucketedQuery = Union{SQLiteParameterizedQuery, MySQLParameterizedQuery}
# The closed set of collectors, the type of both `parameters` slots; read through `with_collector`.
const ParamCollector = Union{PgParameterizedQuery, SQLiteParameterizedQuery, MySQLParameterizedQuery}

# ExistsObject is a standalone EXISTS predicate, not a binary operator.
# It is defined here — before FilterType — because FilterType references it
# and Julia evaluates constant definitions sequentially at load time.
# ExistsObject inherits SQLType (not SQLTypeOper) to avoid accidental access to
# the .column / .values contract that SQLTypeOper implies.
#
# #1907: `negated` is the `NOT` of `NotExists(q)`, part of the node rather than a wrapper around it. One
# type keeps every consumer of the predicate (the filter and projection walks, `Q`/`Qor`, the kind and
# formatter, the tree copy, the OuterRef walks) shared by both spellings; only the keyword
# `_build_exists_query` prints differs. It is not a generic negation (#207): `EXISTS` is never NULL, so
# `NOT EXISTS` has no third state to invert.
@kwdef mutable struct ExistsObject <: SQLType
  query::SQLObjectHandler
  negated::Bool = false
end
"""
    Exists(query::SQLObjectHandler) -> ExistsObject

Wrap a subquery as a SQL `EXISTS` predicate. Renders as `EXISTS (SELECT 1 … LIMIT 1)`, so it
answers "is there at least one match?" without counting or fetching the child rows.

Correlate the subquery to the current outer row with [`OuterRef`](@ref); the result can be used
two ways.

**As a filter predicate** — pass it positionally to `filter`, alongside ordinary pairs or inside
[`Qor`](@ref):

```julia
# Results whose driver set a lap under 90 s in that same race
fast_laps = M.Lap_times.objects.filter(
    "raceid"             => OuterRef("raceid"),
    "driverid"           => OuterRef("driverid"),
    "milliseconds__@lte" => 90_000,
)

n = M.Result.objects.filter(Exists(fast_laps)).count()
```

**As a projected boolean column** — pair it with an alias inside `values`:

```julia
standings = M.Driver_standings.objects.filter("driverid" => OuterRef("driverid"))

query = M.Driver.objects
query.values("surname", "has_standings" => Exists(standings))
```

A projected `Exists` reads back as a `Bool` on both engines; SQLite evaluates it to `0`/`1`, which
PormG reads back as a `Bool` (#965).

A `limit()` or `offset()` on the subquery is honored: `Exists(sub.limit(0))` is always false, and
`Exists(sub.offset(2))` asks whether `sub` has a third row (#1053). Its `order_by()` is dropped,
because an `EXISTS` answer cannot depend on it.

See also [`NotExists`](@ref) for the negated form, [`Subquery`](@ref) for the scalar (single-value)
form and [Subqueries and CTEs](read/subqueries_and_ctes.md).
"""
Exists(query::SQLObjectHandler) = ExistsObject(query=query)

"""
    NotExists(query::SQLObjectHandler) -> ExistsObject

The negated [`Exists`](@ref): renders as `(NOT EXISTS (SELECT 1 … LIMIT 1))`, true when the subquery
has no row. The parentheses keep it one operand where it is compared (a filter on its projection
alias): `NOT` binds looser than `=` or `IN`. It is usable everywhere `Exists` is — a positional
filter predicate (alone, next to pairs, inside [`Qor`](@ref)), a projected boolean in `values`,
correlated with [`OuterRef`](@ref) — and renders the subquery's own `.with(...)` the same way.

```julia
# Drivers who never won a race
wins = M.Result.objects.filter("driverid" => OuterRef("driverid"), "positionorder" => 1)
M.Driver.objects.filter(NotExists(wins)).values("forename", "surname").list()

# Projected: one Bool per driver
M.Driver.objects.values("surname", "never_won" => NotExists(wins)).list()
```

**`NotExists` or `__@nin` with a subquery.** Both are anti-joins, with two differences:

- **The plan, on PostgreSQL.** As a filter ANDed with the rest of the `WHERE`, over a plain
  correlated subquery, PostgreSQL plans `NOT EXISTS` as an anti-join at any size, whatever the
  columns. `NOT IN (subquery)` becomes one only when PostgreSQL can prove neither side is NULL
  (PostgreSQL 19 and later); otherwise it runs a `SubPlan`, hashed only while the subquery's rows fit
  in `work_mem`, and past that rescanned once per outer row. For a large subquery prefer `NotExists`.
- **A NULL outer value.** `"driverid__@nin" => sub` drops a row whose `driverid` is NULL (`NULL NOT
  IN (…)` is unknown), while `NotExists` keeps it, since no subquery row matches it.

For every outer row exactly one of `Exists(q)` and `NotExists(q)` holds (`EXISTS` is never NULL), so
`count(filter(Exists(q))) + count(filter(NotExists(q))) == count()`.

`NotExists` is a predicate of its own, not a general negation: there is no `.exclude()` or `~Q`
(#207).
"""
NotExists(query::SQLObjectHandler) = ExistsObject(query=query, negated=true)
Base.deepcopy(x::ExistsObject) = ExistsObject(query=deepcopy(x.query), negated=x.negated)

# #1907: how a refusal or a struct source names the predicate, as the caller spelled it.
_exists_label(x::ExistsObject)::String = x.negated ? "NotExists" : "Exists"

# SubqueryObject is a scalar single-column subquery: a SELECT-list column (#92) or a filter value (#926).
# Like ExistsObject it inherits SQLType directly. It is rendered via query() and correlated with the
# enclosing query through OuterRef. It is defined before FieldPart (below), which is widened to admit
# it so an SQLField.field can carry it until get_select_query resolves it to SQL text.
@kwdef mutable struct SubqueryObject <: SQLType
  query::SQLObjectHandler
end
"""
    Subquery(query::SQLObjectHandler) -> SubqueryObject

Project a **scalar correlated subquery** as a column of the enclosing `SELECT` (#92) — one value
per outer row, computed by its own sub-`SELECT`.

The inner query must select exactly **one** column, and it correlates to the outer row through
[`OuterRef`](@ref). Always project it with an alias — a bare `Subquery(...)` inside `values`
raises.

```julia
# How many standings rows each driver has — one exact count per driver
standings = M.Driver_standings.objects
standings.filter("driverid" => OuterRef("driverid"))
standings.values("t" => Count("driverstandingsid"))

query = M.Driver.objects
query.values("surname", "total_standings" => Subquery(standings))
df = query |> DataFrame
```

This is the fan-out-safe way to aggregate across a to-many relation: two `Subquery` columns over
two different relations stay exact, where a joined `values(Count(...), Count(...))` would
row-multiply (the guard for that is #74).

It is also a **filter value** (#926), as in Django's `filter(grid=Subquery(...))`:
`filter("milliseconds" => Subquery(fastest))` renders `"milliseconds" = (SELECT …)`, and so do
`F("milliseconds") == Subquery(fastest)`, a `Q`/`When` condition and a join condition.
`@in`/`@nin` take the query itself instead, unwrapped.

It is also an **`update` value** (#1320), as in Django's `update(number=Subquery(...))`:
`update("number" => Subquery(latest))` renders `SET "number" = (SELECT …)`. A subquery that is no
number is refused into a number field, as an `F` expression is (#1297).

!!! note "Outer `GROUP BY` — guarded (#194)"
    A correlated subquery that is evaluated *after* the outer query groups — in the `SELECT` list or
    in `HAVING` — is only well-defined when its correlated column is grouped. When it is not, PormG
    raises a `QueryBuildError` naming the ungrouped column, on both backends and before any SQL
    runs — left to the database, PostgreSQL refuses it while SQLite evaluates the subquery against
    an *arbitrary* row of each group and returns a plausible-looking wrong number. A subquery
    evaluated *before* grouping is not checked: one in `WHERE` or a join condition, one inside an
    aggregate's argument (`Sum(Case([When("grid" => Subquery(…), then = 1)], default = 0))`), and
    one inside a projection that is itself a `GROUP BY` key. See
    [Subqueries and CTEs](read/subqueries_and_ctes.md).

See also [`Exists`](@ref) for the boolean form and [`OuterRef`](@ref) for the correlation.
"""
Subquery(query::SQLObjectHandler) = SubqueryObject(query=query)
Base.deepcopy(x::SubqueryObject) = SubqueryObject(query=deepcopy(x.query))
# Defensive backstop: a SubqueryObject is always resolved to a string by get_select_query before any
# string()/show consumer sees it (audited). If one ever leaked, this keeps it legible rather than dumping
# the whole struct into a SQL string.
Base.show(io::IO, ::SubqueryObject) = print(io, "Subquery(…)")

#
# Type Aliases for Heavy Unions
#
"""Filter components: Operator objects, Q (AND), Qor (OR), F expressions, and EXISTS predicates."""
const FilterType = Union{SQLTypeQ,SQLTypeQor,SQLTypeOper,SQLTypeF,ExistsObject}

"""
Key for the per-build memos (`SQLInstruction.cache`, `tab_field_cache`, `json_lookup_paths`):
`(root, name)`, where `root` names which namespace the name was drawn from —
`:base` (the query's own model: field paths and join paths), `:cte` (a `.with(...)` label, #444) or
`:joined` (a `cjoin_on` alias, #481).

`row_path` is deliberately NOT one of these — it stays a vector of paths (`nothing` until the first,
#1593) and simply does not record
CTE hops, nor (since #484) `cjoin_on` aliases (`_insert_join`'s `track_path`). Do not "unify" it onto
this key: it is the PATH namespace's membership set, a CTE hop has no `custom_join` entry for the
path materialization loop to skip, and recording one at all is what made a user's own join vanish.

#474 — the two namespaces this discriminates are a CTE's own names and the base model's field/join
names, and #444 fixed a CTE reference's output name at `"<cte>__<path>"`, which is byte-identical to
the field path `"<fk>__<col>"`. Whichever expression memoized first therefore claimed the entry for
both, which is how `.with("parent" => cte)` plus `filter("parent__sku" => "S")` filtered the CTE's
column and left the ForeignKey's join unused.

A `"cte:"` STRING PREFIX was tried first and is not sufficient, which is worth recording because it
looks sufficient: `Models.Model(name, ::AbstractDict{String,PormGField})` (the #317 import path) does not
run `format_fild_name`, so a field may legitimately be named `cte:x` — and then a `cjoin` keyed
`"cte:x"` collides with the prefixed key of a CTE named `x`, silently dropping the cjoin's whole
join, and an FK named `cte:x` collides in the memo, reproducing the very defect above. A prefix over
an unvalidated name space is a uniquifier; a tuple is a namespace. `Tuple` rather than a struct so
`==`/`hash` come from Base with the right value semantics for the `String` half.

#478 — build one with `memo_key` and read the memos through the verbs in `memos.jl`, which is the
only file that may name the three fields. Constructing a key inline is what restated the keying rule
at forty sites and made #474's defect reachable; `test/unit/test_memo_interface.jl` enforces it.

#481 widened the namespace half from `Bool` to `Symbol` because a THIRD namespace joined it: a
`cjoin_on` alias. `_cjoin_on` refuses only a duplicate alias, so an alias may legitimately equal a
ForeignKey field name AND a CTE name (the #474 coexistence proof pins that shape), which makes
`Joined("d", "surname")`'s output name `"d__surname"` byte-identical to both the field path and the
CTE reference. A `Bool` cannot hold three values, and adding a second flag would put the same
"which of these is set" question back into every reader — so the tag names the namespace outright.
"""
const MemoKey = Tuple{Symbol,String}

"""Field references in SQL: text, functions, string names, projected subqueries (Subquery/Exists, #92), a CTE column handle (`CTE(name, path)`, #444), or a joined-copy column handle (`Joined(alias, path)`, #481)."""
const FieldPart = Union{SQLTypeText,SQLTypeFunction,String,SQLTypeF,SubqueryObject,ExistsObject,SQLTypeCTE,SQLTypeJoined}

# #537 — exactly what is CONSTRUCTED, no wider. Every site that builds an `OperObject` produces one
# of the two: the `_get_pair_to_oper` arms wrap the parsed path in an `SQLField`, `OP(...)` wraps a
# `String` in one or passes a function through, and `_check_function` plus the two retag walkers
# (`build_helpers.jl`, `ctes.jl`) rebuild from those. `String`, `SQLTypeF`, `SQLTypeCTE`,
# `SQLTypeJoined` and the `Vector` member were admissions nothing ever built — a CTE or joined
# handle in the column position is normalized into an `SQLField` by `_retag_*_field!` before it
# gets here. This reconciles the slot with `OP`'s accepted set, which #537 found to be two different
# widths; `test_op_function_column.jl` and `test_node_admission.jl` pin it.
"""The left-hand side of an operator predicate: a resolved field, or a SQL function over one."""
const ColumnPart = Union{SQLTypeField,SQLTypeFunction}

# #444: `SQLTypeCTE` — PARTITION BY a CTE column worked before the change (the reference was a
# plain String, already admitted here) and must keep working. #481: `SQLTypeJoined` for the same
# reason one level up — `F("d.col")` was a plain String here too.
#
# #612: this comment sits ABOVE the docstring, not between it and the `const`. A comment there
# detaches the docstring silently — `@doc` binds to the next expression and a comment is not one.
"""Window PARTITION BY expressions."""
const WindowPartitionPart = Union{String,SQLTypeField,SQLTypeFunction,SQLTypeF,SQLTypeCTE,SQLTypeJoined}

# #444: `SQLTypeCTE` — a window ORDER BY over a CTE column worked before the change; it is also
# the second site (after the fluent `order_by`) where `CTE(...; desc = true)` is meaningful. #481:
# `SQLTypeJoined` likewise.
#
# #612: above the docstring, not between it and the `const` — see `WindowPartitionPart`.
"""Window ORDER BY expressions."""
const WindowOrderPart = Union{String,SQLTypeOrder,SQLTypeCTE,SQLTypeJoined}

# #887 — `SubqueryObject`: a subquery is one value per row, which is all a window VALUE function
# reads (`LAG((SELECT …), 1) OVER (…)`), so `Lag(Subquery(s))` and its four siblings take one, as the
# scalar functions do since #878. Every consumer of the slot has an arm for it: `_check_function` and
# `_retag_cte_string` pass it through, `_get_select_query(::WindowFunction)` renders it with the
# projection's alias (for #194), and a CTE body refuses it with the `Cast` hint. The two `_retag_*_column`
# walks never meet one — they walk the parse of a `CTE`/`Joined` path string.
#
# #612: above the docstring, not between it and the `const` — see `WindowPartitionPart`.
"""Window function column SLOT — what `WindowFunction.column` may hold. The vocabulary a CALLER may
write is the wider `WindowColumnArg` below (#603)."""
const WindowColumnPart = Union{Nothing,String,SQLTypeField,SQLTypeText,SQLTypeFunction,SQLTypeF,SQLTypeCTE,SQLTypeJoined,
                               SubqueryObject}

# #603 — the ARGUMENT vocabulary for the window VALUE functions (`Lag`, `Lead`, `FirstValue`,
# `LastValue`, `NthValue`): what a CALLER may write, as against what the node may HOLD. Those five
# normalize through `_norm_fn_arg` before the value reaches `WindowFunction.column`, so the slot
# above keeps naming the concrete `String` and no view can ever be stored.
#
# DERIVED from its sibling, never restated. The two drift directions are not symmetric, which is
# what makes the derivation load-bearing rather than tidy: a member added to `WindowColumnPart`
# alone becomes a `MethodError` at the constructor and `test_node_admission.jl` catches it, because
# that probe drives the slot THROUGH `Lag`. A member added here alone would be admitted, ride
# through `_norm_fn_arg`'s identity arm, and die inside `convert` on the slot — outside the
# taxonomy — and `test_node_admission` would NOT catch it, because its loop walks
# `uniontypes(WindowColumnPart)` and would never probe a member that exists only here.
const WindowColumnArg = Union{WindowColumnPart,AbstractString}

"""Optional strings (often used for aliases or configs)."""
const OptionalString = Union{String,Nothing}

"""Database connections."""
const ConnType = Union{_SQLEngine,Nothing}

# #1034 phase 3 step 2c — what the integer-division view (#1111) answers for a computed CTE column,
# asked while the body could still resolve its paths: `divided`, the column divided
# (`_whole_numeric_operand`), and `quotient`, the column itself when it is such a quotient (a division
# kind of `_concat_textless_operand`, or D5's `:zero_scale_decimal`, a zero-scale cast SQLite does not
# round). Each is a `(kind, what)` or `nothing`. The type walk cannot carry either: they hold where it
# names no kind (a `Sum` it cannot type), and a sum and its quotient have that same no-kind; a
# zero-scale cast's kind is the whole `CDecimal(p, 0)` whatever its operand. #1482: `json_key`, the
# column carries an uncast JSON key's value (`_json_number_side`: `(what, flag)`), so arithmetic over
# it outside is refused as over the key itself (#1483); its kind can be an integer (`Coalesce(key, 0)`).
const CTEDivision = @NamedTuple{divided::Union{Tuple{Symbol,String},Nothing}, quotient::Union{Tuple{Symbol,String},Nothing},
                                json_key::Union{Tuple{String,String},Nothing}}
"""CTE configuration dictionary: what `.with(...)` declared (`"query"`, `"join_field"`, `"join_type"`).
Nothing a build derives is stored here; that is `CTEState`, on the build's instruction (#1624)."""
const CTEDict = Dict{String,Union{SQLObjectHandler,Pair,String,Nothing}}

# #1624 — what building one CTE's body derives about its columns, kept on the BUILD (the declaring
# query's `InstructionObject.cte_state`) and never written into the handler. These four used to be keys
# of the handler's `CTEDict` (`"model"`, `"kinds"`, `"divisions"`, `"unapplied"`), and the body's kinds
# its `projection_kinds`: a write into the caller's query, which is why every read deep-copied it.
#   * `model` — the synthetic model the outer query resolves `CTE(...)` paths against (#376, #544);
#   * `kinds` — the type of each column's expression (`_expression_kind`, #1147);
#   * `divisions` — the division answers of each computed column that has one (#1034 phase 3 step 2c);
#   * `unapplied` — the columns whose read kind is a declared decimal the engine left unapplied (#1110);
#   * `body_kinds` — the body build's read kind per column (`projection_kinds`, #564).
struct CTEState
  model::Models.ModelType
  kinds::Dict{String,CanonicalType}
  divisions::Dict{String,CTEDivision}
  unapplied::Set{String}
  body_kinds::Dict{Symbol,CanonicalType}
end

# #487 — one materialized JOIN, typed by KIND.
#
# `InstructionObject.row_join` used to be a `Vector{Dict{String,Union{String,Vector{FilterType}}}}`
# whose kind — model hop, keyed CTE, cross-joined CTE, anchor-less `cjoin_on` — was a set of string
# booleans (`"no_anchor" => "1"`, `"cte" => "1"`, `"cross" => "1"`, `"to_many" => "1"`) that every
# reader probed with its own idiom. The same defect #484 removed one layer up, in the config
# namespace: the type IS the kind now, so a reader asks `isa` and the render path is selected by
# what the row is rather than by which tags it happens to carry. Every slot every kind renders is a
# real field; a slot a kind does not have (a `CrossJoin`'s key columns, a `CteJoin`'s ON predicates)
# no longer exists as an empty-string sentinel a consumer has to know to skip.
#
# All four are immutable. The join builder writes to a row at three moments, and each is a
# replacement rather than an edit: the shared tail applies a `cjoin`/`on()` override through
# `_with_config` (a copy), and `_apply_many_to_many_branch` stamps `to_many` onto the dedup SURVIVOR
# through `_flag_to_many!`, which replaces the slot in `row_join`. Nothing holds a row across either.
#
# The two slots every kind shares by name — `alias_a` / `alias_b`, and `a` / `b` — are read
# generically by the alias allocator, the dedup, the JOIN renderer and the UPDATE-FROM renderer, so
# they are spelled the same in all four structs on purpose.
abstract type JoinRow end

# A model-to-model equi-join: a forward ForeignKey / OneToOne hop, a reverse-relation hop, or either
# half of a many-to-many expansion (the through-table hop and the related-table hop are two of these).
# `to_many` marks the many-side of a reverse or M2M hop for the #74 fan-out guard; `on_conditions`
# carries a `cjoin`/`on()` entry's predicates, AND-appended to the equi-anchor at render.
Base.@kwdef struct ModelJoin <: JoinRow
  a::String                      # source relation (physical table, or a CTE name on a hop out of one)
  alias_a::String
  key_a::String                  # physical column on the source side (`field_db_column` / `model_column`)
  b::String                      # target physical table
  alias_b::String
  key_b::String                  # physical column on the target side
  how::String                    # "INNER" / "LEFT" — interpolated raw into ` <how> JOIN `
  to_many::Bool = false
  on_conditions::Vector{FilterType} = FilterType[]
  # #2061: every row of the model on the source side has a match, by the model's own declaration: a forward key that is NOT
  # NULL and has a database constraint (`_forward_always_matches`). An INNER join on it drops none of them. Whether the
  # source side of THIS join is that model's rows is asked by the reader (`_changes_rows`): out of a CTE or a LEFT join the
  # key can be NULL whatever the model says.
  always_matches::Bool = false
end

# A keyed `.with(name => sub, join_field = main => cte)` hop. `key_b` is the CTE's PROJECTION
# ALIAS, not a physical column (#64/#376) — the one dual-natured key slot, which is why the #394
# quoting table lets the render site stay escape-only: `_with` validated the name at declaration.
# It never carries ON predicates or a join-type override: a CTE has no `custom_join` entry by
# construction (#474), and its join type comes from the `.with(...)` declaration.
Base.@kwdef struct CteJoin <: JoinRow
  a::String
  alias_a::String
  key_a::String
  b::String                      # the CTE name
  alias_b::String
  key_b::String                  # the CTE's projection alias
  how::String
end

# An unkeyed `.with(name => sub)`: `CROSS JOIN`, no ON clause, no join type (#44). The correlation
# is supplied by the outer query's `filter(...)`, which is why a predicate that lands here is refused
# rather than rendered (#424).
Base.@kwdef struct CrossJoin <: JoinRow
  a::String
  alias_a::String
  b::String                      # the CTE name
  alias_b::String
end

# A `cjoin_on` join (#45): `alias_b` is the user's alias and `on_conditions` is the ENTIRE ON clause —
# no equi-anchor is emitted, so there are no key columns to carry.
# `to_many` is what `_cjoin_on_to_many` could NOT rule out (#174): true unless the ON clause provably
# matches at most one target row per base row. Required, not defaulted, on purpose: unlike a
# `ModelJoin`, nothing stamps it later, and a forgotten `false` is the silent-inflation direction.
Base.@kwdef struct AnchorlessJoin <: JoinRow
  a::String
  alias_a::String
  b::String
  alias_b::String
  how::String
  on_conditions::Vector{FilterType}
  to_many::Bool
end

# The dedup identity `_insert_join` compares. Deliberately KIND-AGNOSTIC and shaped exactly like the
# `(a, b, key_a, key_b, alias_a)` tuple the dict rows compared, because putting the kind in would be
# observable: a CTE row and a model row agree on `b` only when a CTE is named after a physical
# table, `_with` refuses that for every table reachable from the registered models — but its walk is
# one module deep, and SQL would resolve both joins to the CTE regardless, so a kind discriminator
# could only ever render a second join reading the wrong relation (#479, `_insert_join`).
#
# The sentinels the kinds without key columns contribute are the ones their dict rows carried: a
# `CrossJoin`'s empty strings collapse every reference to the same unkeyed CTE onto one `CROSS JOIN`,
# and an `AnchorlessJoin` contributes its own alias, which is what keeps two `cjoin_on` joins to the
# same target apart — `alias_b` is not in the tuple, so it has to arrive through `key_a`.
_key_a(r::Union{ModelJoin,CteJoin})::String = r.key_a
_key_a(::CrossJoin)::String = ""
_key_a(r::AnchorlessJoin)::String = r.alias_b
_key_b(r::Union{ModelJoin,CteJoin})::String = r.key_b
_key_b(::Union{CrossJoin,AnchorlessJoin})::String = ""
_dedup_key(r::JoinRow) = (r.a, r.b, _key_a(r), _key_b(r), r.alias_a)
# `_dedup_key(r)` for a row read off `row_join` at the abstract `JoinRow` (#1599 layer 5): one arm per kind, each
# the method at its concrete type; a row type defined elsewhere takes the one dynamic call, behind `@noinline`.
# `_insert_join` compared every row's key through a closure handed to `filter`, a call the trimmed
# `values("name", "cn" => "circuitid__name")` stopped at (the closure on a `ModelJoin`).
@noinline function _dedup_key_at(@nospecialize(r::JoinRow))
  r isa ModelJoin && return _dedup_key(r)
  r isa CteJoin && return _dedup_key(r)
  r isa CrossJoin && return _dedup_key(r)
  r isa AnchorlessJoin && return _dedup_key(r)
  return _dedup_key_other(r)
end
@noinline _dedup_key_other(@nospecialize(r)) = _dedup_key(r)
# Whether row `r`'s key is `key`, the comparison made at the key's and the row's types: `_dedup_key_at`'s answer is
# untyped (its open arm), so `==` on it dispatched at run time (`==(::NTuple{5,String}, ::NTuple{5,String})`).
# The open arms assert the answer is a `Bool`, as `filter` asserted its predicate's.
@noinline function _dedup_key_equal(@nospecialize(r::JoinRow), @nospecialize(key))
  key isa NTuple{5,String} || return (_dedup_key_other(r) == key)::Bool
  r isa ModelJoin && return _dedup_key(r) == key
  r isa CteJoin && return _dedup_key(r) == key
  r isa CrossJoin && return _dedup_key(r) == key
  r isa AnchorlessJoin && return _dedup_key(r) == key
  return (_dedup_key_other(r) == key)::Bool
end
# The matching row's `alias_b` for `_insert_join`, at the row's kind; a row type defined elsewhere is read behind
# `@noinline` and asserted a `String`, as the read it replaces asserted it (`check[1].alias_b::String`).
@noinline function _dedup_alias_b(@nospecialize(r::JoinRow))
  r isa ModelJoin && return r.alias_b
  r isa CteJoin && return r.alias_b
  r isa CrossJoin && return r.alias_b
  r isa AnchorlessJoin && return r.alias_b
  return _dedup_alias_b_other(r)
end
@noinline _dedup_alias_b_other(@nospecialize(r)) = getproperty(r, :alias_b)::String

# `r.alias_a` / `r.alias_b` for a row read off `row_join` at the abstract `JoinRow` (#1599 layer 5): one arm
# per kind, each a `String` read at its concrete type. A `getproperty` on the abstract row dispatches at run
# time, and in a `juliac --trim` image its answer is `Any`, so a collection built from it is a `Vector{Any}`
# that no compiled call takes. A row type defined elsewhere takes the one dynamic read, behind `@noinline`.
@noinline function _join_alias_a(@nospecialize(r::JoinRow))::String
  r isa ModelJoin && return r.alias_a
  r isa CteJoin && return r.alias_a
  r isa CrossJoin && return r.alias_a
  r isa AnchorlessJoin && return r.alias_a
  return _join_alias_other(r, :alias_a)
end
@noinline function _join_alias_b(@nospecialize(r::JoinRow))::String
  r isa ModelJoin && return r.alias_b
  r isa CteJoin && return r.alias_b
  r isa CrossJoin && return r.alias_b
  r isa AnchorlessJoin && return r.alias_b
  return _join_alias_other(r, :alias_b)
end
@noinline _join_alias_other(@nospecialize(r), name::Symbol)::String = getproperty(r, name)
# `hasproperty(r, :b) ? String(r.b) : nothing` the same way (#1599 layer 5): the relation a row joins, which every
# PormG row kind declares (`b::String`); MySQL's ORDER BY column check asked it of the abstract row (`_from_column_names`)
# and the trimmed `order_by("-cn")` stopped at `hasproperty(::ModelJoin, :b)`. A row type defined elsewhere is asked
# as before, behind `@noinline`.
@noinline function _join_b(@nospecialize(r::JoinRow))::Union{Nothing,String}
  r isa ModelJoin && return r.b
  r isa CteJoin && return r.b
  r isa CrossJoin && return r.b
  r isa AnchorlessJoin && return r.b
  return _join_b_other(r)
end
@noinline _join_b_other(@nospecialize(r)) = hasproperty(r, :b) ? String(getproperty(r, :b)) : nothing
# `r.how` the same way (#1599 layer 5): the join type the outer-join check reads. A `CrossJoin` has none, and
# both callers skip it before asking.
@noinline function _join_how(@nospecialize(r::JoinRow))::String
  r isa ModelJoin && return r.how
  r isa CteJoin && return r.how
  r isa AnchorlessJoin && return r.how
  return _join_alias_other(r, :how)
end

# The predicates a row appends to (or, for an `AnchorlessJoin`, substitutes for) its equi-anchor.
# Empty for the two CTE kinds, which cannot carry any.
_on_conditions(r::Union{ModelJoin,AnchorlessJoin})::Vector{FilterType} = r.on_conditions
_on_conditions(::Union{CteJoin,CrossJoin})::Vector{FilterType} = FilterType[]

# #74: is this row the many-side of a to-many relation? For a `cjoin_on` row: could it be (#174)?
_to_many(r::Union{ModelJoin,AnchorlessJoin})::Bool = r.to_many
_to_many(::JoinRow)::Bool = false

# #394: does this row name a CTE — i.e. a relation a statement that emits no `WITH` never declares?
_joins_cte(::Union{CteJoin,CrossJoin})::Bool = true
_joins_cte(::JoinRow)::Bool = false

# The join type the NEXT hop inherits (`_hop_join_type`'s `previus_how` turns a `LEFT`
# parent into a `LEFT` child). A `CrossJoin` has none: its dict row carried the sentinel `"CROSS"`
# purely so a deep path after an unkeyed CTE reached the "not a foreign key" error instead of a
# `KeyError`, and every consumer tests `== "LEFT"` only, so `nothing` renders identically.
_prev_how(r::Union{ModelJoin,CteJoin,AnchorlessJoin})::Union{String,Nothing} = r.how
_prev_how(::CrossJoin)::Union{String,Nothing} = nothing

# The shared tail of `_build_row_join`: fold a `cjoin`/`on()` entry's join-type override and ON
# predicates into the hop's row, by copy. Only a `ModelJoin` can receive one — the CTE kinds admit
# exactly the `(nothing, nothing)` the tail passes when `cte == true`, so a config reaching a CTE row
# is a `MethodError` at the call site rather than a silently ignored tag.
function _with_config(row::ModelJoin, join_type_override::Union{String,Nothing},
                      join_filters::Union{Vector{FilterType},Nothing})::ModelJoin
  how = join_type_override === nothing ? row.how : join_type_override
  on_conditions = (join_filters === nothing || isempty(join_filters)) ? row.on_conditions : join_filters
  return ModelJoin(a = row.a, alias_a = row.alias_a, key_a = row.key_a,
                   b = row.b, alias_b = row.alias_b, key_b = row.key_b,
                   how = how, to_many = row.to_many, on_conditions = on_conditions,
                   always_matches = row.always_matches)
end
_with_config(row::Union{CteJoin,CrossJoin}, ::Nothing, ::Nothing) = row

# #1367: the same row, joined `how` — by copy, as `_with_config`.
_with_how(row::ModelJoin, how::String)::ModelJoin =
  ModelJoin(a = row.a, alias_a = row.alias_a, key_a = row.key_a,
            b = row.b, alias_b = row.alias_b, key_b = row.key_b,
            how = how, to_many = row.to_many, on_conditions = row.on_conditions, always_matches = row.always_matches)

# #2061: can this join change the rows a query returns? `repeats` says whether a repeated row counts (`count()`, a probe
# past an OFFSET) or only a dropped one does (`exists()`). A join that can do neither is a to-one LEFT, or an INNER one
# every source row has a match for and no `on()` condition narrows. `from_model` says the join leaves the base table or a
# model joined INNER, so its key is a column of a row that is there. A CTE is taken as able to do both, since nothing
# declares its key unique; a row type defined elsewhere is too. One arm per kind, as `_join_alias_a`.
@noinline function _changes_rows(@nospecialize(r::JoinRow), repeats::Bool, from_model::Bool)::Bool
  if r isa ModelJoin
    (repeats && r.to_many) && return true
    return !(r.how == "LEFT" || (r.how == "INNER" && from_model && r.always_matches && isempty(r.on_conditions)))
  end
  r isa CteJoin && return repeats || r.how != "LEFT"
  r isa AnchorlessJoin && return (repeats && r.to_many) || r.how != "LEFT"
  return true
end

# #1002: one hop that can change how many times a base row appears — what `_check_join_cardinality`
# reads. `kind` is the relation (`:reverse`, `:many_to_many`, or `:forward` for a link to a non-unique
# column); `repeats` is the row's `to_many` (a reverse OneToOne is a reverse hop that does not repeat,
# but its INNER join can still drop a base row); `key` the canonical path, `path` the spelling the
# traversal used, `target` the model reached and `binding` the Julia name a user types for it (the
# #343 slot; empty for a forward link, whose field holds no binding). `introducer` is the first `RenderScope.introducer` that
# reached the hop to evaluate something (what a refusal names), `declared` whether a projection or an
# `on()` / `cjoin` path reached it, and `cjoin_on` whether a `cjoin_on` condition did — the one
# introducer for which a dropped base row is as wrong as a repeated one (#992). `ordered` says an
# `order_by` term reached it: in an aggregating query that term joins GROUP BY.
# `link`/`outer_column` name a one-hop reverse relation's columns, for the `Exists(...)` the refusal
# suggests; empty otherwise.
@kwdef mutable struct JoinReach
  key::String
  path::String
  kind::Symbol
  target::String
  binding::String
  repeats::Bool
  introducer::Symbol
  declared::Bool
  cjoin_on::Bool
  ordered::Bool = false
  link::String = ""
  outer_column::String = ""
  # #1367: a WHERE leaf that must also see a parent with NO row here reached the hop — an OR arm, or the
  # column of `__@isnull => true` (`RenderScope.outer`). `_promote_outer_joins!` makes such a reverse
  # or ManyToMany join LEFT.
  outer::Bool = false
  # #74: a ManyToMany path reached the row, whatever reached it first, so it hangs from a link row; and whether each link row
  # has one such row, which a link key that names a column not declared unique does not say.
  many_to_many::Bool = false
  one_per_link::Bool = true
end

# #2042: what a relation path (`raceid__circuitid`) resolved to in this build, so the next column behind it looks
# up only its last segment: the alias its row survived dedup under, the model it reaches, and the reaches its hops
# recorded (`nothing` when no hop records one: a path of to-one forward hops). `_reach_again!` notes the new reach
# on each of those, as the walk would. Held by the `relation_joins` memo (`memos.jl`).
struct RelationJoin
  alias::String
  model::Models.ModelType
  reaches::Union{Nothing,Vector{JoinReach}}
end

# #2067: one relation hop, as it was reached: the row it is joined by (the alias that
# survived dedup), its canonical path (a ManyToMany's two rows both have its path), the join type the relation gives it on
# that path, before any `on(join_type = …)`, and whether it is a reverse or ManyToMany hop (`outward`), which a parent may
# have no row for. Two paths that reach one row leave two of these, and `_settle_shared_joins!` gives the row what both ask for.
struct JoinHop
  alias::String
  key::String
  how::String
  outward::Bool
end

#
# SQLTypeArrays Objects
#
@kwdef mutable struct SQLArrays <: SQLTypeArrays # TODO -- check if I need to use this
  count::Integer = 1
  array_string::Array{String,2} = Array{String,2}(undef, 20, 3)
  array_int::Array{Integer,2} = Array{Integer,2}(undef, 20, 3)
end

"""
One `OuterRef` that rendered inside a correlated `Subquery`/`Exists` (#194), with the phase it was
evaluated in (#932).

Spelled once, as a named type, because two places have to agree on it exactly: the recorder in
`_get_filter_query(::OuterRefObject, …)` writes it, and `_ungrouped_correlation_error_msg` reads it.
Written out twice as an anonymous `NamedTuple` they could drift without a type error.

- `label` — the projection's output name (`"n_standings"`), what the user sees as the offending column
- `ref` — what the user WROTE (`"driverid"`, or the literal `"pk"`)
- `column` — the RESOLVED outer column name (`OuterRef("pk")` → `"driverid"`)
- `expr` — the rendered outer SQL (`"Tb"."driverid"`), comparable to the group set
- `phase` — `:row` when the outer query reads it before GROUP BY, `:group` after (see `RenderScope`)
- `group_key` — whether it sits inside an expression the outer query groups by whole

`ref` and `column` differ only for `OuterRef("pk")`, and the distinction is load-bearing in the error
message: a fix line that echoes `ref` would tell the user to add `"pk"` to `values(...)`, which is a
second error rather than a fix.
"""
const CorrelatedRef = NamedTuple{(:label, :ref, :column, :expr, :phase, :group_key),
                                 Tuple{String,String,String,String,Symbol,Bool}}

# One at-risk aggregate the #74 fan-out guard records (`InstructionObject.agg_sources`): the source
# alias, the function, the projection's label and whether it is DISTINCT. Named so the lazy field and
# its accessor spell the type once (#1593).
const AggSource = NamedTuple{(:alias, :func, :label, :distinct),Tuple{String,String,String,Bool}}

"""
    RenderScope

The dynamic render state the #194 grouped-correlation guard reads, as one immutable value on
`InstructionObject.scope` (#932). The guard needs one fact about a correlated subquery: is the outer
column read **before** GROUP BY (once per row) or **after** it (once per group)? Only a CLAUSE
answers that, so only clause entry points set it; a node inherits it, however it is spelled. That is
the whole design: SQL has a fixed set of clauses, while the node types a subquery can hide in keep
growing (`Coalesce(Subquery)`, `F(...) == Subquery`, a `When` condition, …), and classifying by node
— by which render entry point a subquery reached — had to be patched for each new one.

- `phase` — `:row` in WHERE, ON and the argument of a grouping aggregate (`Sum(…)`, `Max(…)`: its
  argument is evaluated per input row); `:group` in the SELECT list, HAVING and ORDER BY. A window
  is not a grouping aggregate and keeps `:group`: it runs after GROUP BY. `:group` is also the
  default, so a clause entry that forgets to set the phase over-refuses rather than letting an
  ungrouped correlation through — a loud error instead of wrong rows.
- `label` — what the #194 message calls the column being rendered: the projection's output name,
  the HAVING alias.
- `group_key` — the expression rendering now is itself a GROUP BY key, whole: a projection the
  outer query groups by position, or an ORDER BY term it groups by text. A subquery inside it is
  evaluated per input row to form the key, so its correlation needs no grouped column.
- `join_hop`, `join_side`, `join_left`, `join_right` (#985) — the same move for a different
  question: while a join's ON clause renders, which rows may each column it names belong to. The
  row being joined sets the hop and both alias sets; each comparison sets the side its operands
  render on, and a comparison nested inside a right side stays right (#975). Every column reaches
  `_column_sql`, which checks it — so a node type the build-time walkers do not know is caught here
  instead of naming the wrong row in valid SQL.
- `set_reads` (#1414) — the same place answers a third question: which of this statement's aliases
  did `update()`'s SET clause read? A subquery's columns render on its own instruction, so the answer
  follows SQL's scoping rather than an alias name the rendered text cannot place.

Prior art: PostgreSQL's parser tracks the same thing (`ParseState.p_expr_kind`), and its
`check_ungrouped_columns` does not descend into same-level aggregate arguments.

**Change it only through `with_scope`** (a clause `build` or `update` opens) **or `_with_render_scope`**
(a scope a render opens inside a clause, #1728). Both restore the previous value on return and on
throw. A writer that resets to a constant instead of restoring is right only until two renders nest.

Per instruction, not per task, which is why this is not a `Base.ScopedValue`: a subquery runs its own
`build()` on its own instruction, with its own clauses, while the OuterRef it renders must read the
OUTER instruction's scope — the clause the outer render is suspended in. A task-scoped value would
hand it the inner query's.
"""
@kwdef struct RenderScope
  phase::Symbol = :group
  label::OptionalString = nothing
  group_key::Bool = false
  # #985 — set only while a join's ON clause renders (`build_row_join_sql_text`): the alias of the
  # row the clause belongs to, the side of the comparison being rendered (`:left`, `:right`, or
  # `:none` outside any comparison), and the aliases each side may name. `_record_join_column` reads
  # them where a model column becomes `"alias"."col"` (`_column_sql`), which is #194's move applied to
  # "which row does this column name": recorded at resolution, not walked.
  # Tuples, not vectors: a scope is a VALUE (`with_scope` restores by identity, and two default
  # scopes must compare equal), and a vector field would make every fresh one distinct.
  join_hop::OptionalString = nothing
  join_side::Symbol = :none
  join_left::Tuple{Vararg{String}} = ()
  join_right::Tuple{Vararg{String}} = ()
  # #1002 — what is reaching a join path right now, for the cardinality check (`_check_join_cardinality`).
  # `:projection` and `:join_path` (an `on()` / `cjoin` path) DECLARE the join: the caller asked for its
  # rows. Every other value evaluates something through it — `:filter`, `:order_by`, `:cjoin_on` (a
  # `cjoin_on` condition), `:outer_ref` — and `:other` is the default, so a clause that forgets to set
  # it is checked rather than let through.
  introducer::Symbol = :other
  # #1367 — set while a WHERE leaf renders that must also match a parent with NO row across the relation
  # it reads: every arm of a `Qor`, and the column of `__@isnull => true`. A reverse or ManyToMany hop it
  # reaches records it (`JoinReach.outer`) and is joined LEFT (`_promote_outer_joins!`), where its child
  # key's nullability would have made it INNER. Django's `promote_joins`, for the same two shapes.
  outer::Bool = false
  # #1367 — set while a HAVING predicate renders. HAVING renders inside the filter walk (introducer
  # `:filter`), and an aggregate alias it reads can render its source afresh, whose aggregate argument
  # resets `phase` to `:row`; so neither field tells a HAVING render from a WHERE one, and this does.
  # HAVING filters groups, never the rows a join drops, so it promotes nothing (`_in_where_filter`).
  having::Bool = false
  # #1414 — set while `update()`'s SET clause renders: every alias a column of THIS statement named
  # (`_column_sql` adds it). A `Subquery` in SET builds on its own instruction, so its aliases are not
  # here, while an `OuterRef` resolves on this one, so the outer join its path reads is. `update()`
  # picks UPDATE … FROM when a join's alias is in it. A shared set, not a value: nested scopes copy the
  # reference and collect into it.
  set_reads::Union{Nothing,Set{String}} = nothing
end

# #1596: every field written out, each defaulting to the previous scope's, and the positional
# constructor — static, one small immutable struct per scope change. It used to splat
# `fieldnames(RenderScope)` into the keyword constructor at run time: 40 allocations and a dynamic
# call on every clause of every build. A field added to `RenderScope` is added here too; the
# positional call breaks loudly until it is, and `test_render_scope.jl` names the missing keyword.
_with_scope(s::RenderScope; phase = s.phase, label = s.label, group_key = s.group_key,
            join_hop = s.join_hop, join_side = s.join_side, join_left = s.join_left,
            join_right = s.join_right, introducer = s.introducer, outer = s.outer,
            having = s.having, set_reads = s.set_reads) =
  RenderScope(phase, label, group_key, join_hop, join_side, join_left, join_right,
              introducer, outer, having, set_reads)

"""
    with_scope(f::F, instruc; kw...) where {F}

Run `f()` with `instruc.scope` updated by the keyword fields `kw`, then restore the previous scope —
on return and on throw, so a render that throws (the one-column rule, the nested-CTE guard, an inner
build) never leaves its state behind for the next one. With `_with_render_scope`, the only writer of
`scope`.

Clause level only: the SELECT, WHERE, ORDER BY and join-condition scopes `build` opens, and `update`'s
SET clause. A scope a render opens inside one of those goes through `_with_render_scope` instead
(#1728), so a render does not re-enter this method from inside a clause's closure with another closure
type, which inference treats as recursion and limits (a trimmed image then has no code for the limited
calls). Not covered yet: a nested `build()` (a `Subquery` or `Exists` rendered inside a clause) still
enters this method with its own clause closures while the outer clause's closure is on the stack.
`test_trim_shape_pins.jl` holds the list of call sites.

`f::F` forces a specialization per closure type (#1711), as `with_pool` does (#1622). The keyword
wrapper only passes `f` on to the body, so Julia's heuristic compiled it for `f::Function`, and every
call site then made a dynamic call to its closure from inside it. A caller also keeps each keyword value
concrete: a `Union` value (an `OptionalString` label) makes the keyword `NamedTuple` abstract and the
whole call dynamic, so such a caller splits on the value instead (`get_select_query`).
"""
function with_scope(f::F, instruc::SQLInstruction; kw...) where {F}
  prev = instruc.scope
  instruc.scope = _with_scope(prev; kw...)
  try
    return f()
  finally
    instruc.scope = prev
  end
end

# #1728: the scopes a clause render opens inside itself (a projection's label, a join side, an OR arm, a
# function's row phase) enter here, never through `with_scope`. Specialized on its closure (#1711),
# `with_scope` re-entered from inside one of its own closures with another closure type is what inference
# treats as recursion and limits, so the limited result is never compiled (#1693's measurement with
# `with_pool`). The clause-level scopes `build` and `update` open stay on `with_scope`, and every render
# below them on this method. This moves the boundary, it does not remove the class: render scopes nest
# in each other, so this method is re-entered from its own closures in turn (59 unresolved
# `#_with_render_scope#` bodies in the trimmed fixture's verifier after #1728; open in #1599).
function _with_render_scope(f::F, instruc::SQLInstruction; kw...) where {F}
  prev = instruc.scope
  instruc.scope = _with_scope(prev; kw...)
  try
    return f()
  finally
    instruc.scope = prev
  end
end
# The same with the scope built by the caller (#1599 layer 5). A keyword call is compiled per keyword
# `NamedTuple` type, and a join scope's alias tuples have a length known only at run time
# (`_join_render_scope`), so its keyword call had no compiled target in a trimmed image (the runtime tried
# to infer `kwcall(…join_right::Tuple{String,String}…, _with_render_scope, …)` and raised
# `MissingCodeError`). Built positionally, the scope is one compiled call whatever the lengths.
function _with_render_scope(f::F, instruc::SQLInstruction, scope::RenderScope) where {F}
  prev = instruc.scope
  instruc.scope = scope
  try
    return f()
  finally
    instruc.scope = prev
  end
end

# An aggregate's argument rendered in the `:row` phase (#932), the scope opened here as `_with_render_scope` opens it,
# with no closure (#1599 layer 5). Through `_with_render_scope(() -> _render_function_body(…), instruc; phase = :row)`
# the helper was re-entered with that closure's type from inside the render's own scopes, the nesting inference limits
# (#1728's class), and the trimmed `Count("raceid")` in an aliased projection stopped in type inference of the limited
# call. Without a closure there is no type to vary on re-entry.
function _render_function_body_row(v::SQLTypeFunction, instruc::SQLInstruction, _as::Union{Nothing,String})
  prev = instruc.scope
  instruc.scope = _with_scope(prev; phase = :row)
  try
    return _render_function_body(v, instruc; _as = _as)
  finally
    instruc.scope = prev
  end
end

# Store information to decide the name from table alias in subquery
mutable struct SQLTbAlias <: SQLTableAlias
  count::Int   # #1593: was `Integer`, an abstract field that boxed every `get_alias` increment
end
SQLTbAlias() = SQLTbAlias(0)
function get_alias(s::SQLTableAlias)
  if s.count == 0
    s.count += 1
    return "Tb"
  end
  s.count += 1
  return "R$(s.count -1)"
end

# Return a value to sql query, like value from DjangoSQLText
struct SQLText <: SQLTypeText
  field::Any
  _as::OptionalString
  custom_as::OptionalString
end
SQLText(field::Any; _as::OptionalString=nothing) = SQLText(field, _as, nothing)
SQLText(field::Any, _as::OptionalString) = SQLText(field, _as, nothing)


"""
    SQLField(field, label)

The column or expression an [`SQLOrder`](@ref) sorts by. A plain column needs none: write `SQLOrder("nationality")`. Use it to
order by an expression.

- `field`: a function or an `F` expression, such as `Max("points")` or `F("points") + F("grid")`; also a column name.
- `label`: a name for the term, a `String`. `order_by` needs one, and raises `QueryBuildError` without it. With an expression, `ORDER BY` prints the expression and never the label.

`order_by` on MySQL refuses an expression that binds a value (`F("grid") * 2`), with `BackendCapabilityError`: give it a name in
`values(...)` and order by that name.

```julia
using PormG.QueryBuilder: SQLOrder, SQLField

query = M.Result.objects
query.values("constructorid__name", "best" => Max("points"))
query.order_by(SQLOrder(SQLField(Max("points"), "best_first"); orientation = "DESC"))
# ORDER BY MAX("Tb"."points") DESC NULLS FIRST
```

Its fields are internal: build it with the call above and read nothing from it.
"""
mutable struct SQLField <: SQLTypeField
  field::FieldPart
  _as::OptionalString
  custom_as::OptionalString
  # #474/#481 — which namespace is this expression rooted in? It selects the namespace half of the
  # `MemoKey` this projection memoizes under: `:base`, `:cte` (#444) or `:joined` (#481). It cannot
  # be derived from `_as`: #444 deliberately fixed a CTE reference's `_as` at `"<cte>__<path>"`, the
  # same spelling a field path produces, and `_as` is the OUTPUT column name so it cannot change.
  # `_retag_cte_field!` / `_retag_joined_field!` are the only places that set this.
  # Read it through `memo_key` (`memos.jl`), never directly.
  root::Symbol
  # #1004 — the NAME half of that key, when it is not `_as`. A transform keeps its `@` here
  # (`"raceid__@year"`) while `_as` keeps the output name Django gives it (`"raceid__year"`), which
  # is also the related path to the race's `year`. Keyed by `_as`, the transform claimed that path's
  # memo entry, and a filter or ORDER BY on the path read the transform back. `_path_sqlfield` sets
  # it; the retag helpers prefix it as they prefix `_as`. Read it through `memo_name`, never directly.
  #
  # There is no 4-argument method that defaults it, on purpose: a constructor that rebuilds a node
  # positionally and forgets this slot would drop the `@` silently, which is this bug again. Without
  # one, it is a `MethodError`.
  memo_as::OptionalString
end
SQLField(field::FieldPart; _as::OptionalString=nothing) = SQLField(field, _as, nothing, :base, nothing)
SQLField(field::FieldPart, _as::OptionalString) = SQLField(field, _as, nothing, :base, nothing)
# #508 phase 2 deleted seven hand-written `Base.deepcopy` methods — for `SQLText`, `FExpression`,
# `OuterRefObject`, `CTEReference`, `JoinedReference`, `FObject` and `WindowFunction`. They existed
# to satisfy the #112 discipline — *a copy must share no MUTABLE state with its original* — which an
# immutable node satisfies for free; `JoinedReference` had been immutable since #481 and kept one
# only for symmetry with the others. Do not re-add one: a node type that needs a copy method to be
# safe is a node type that should not have been mutable.
#
# Three survive, and each for a reason that is NOT mutability. (#540 deleted a fourth: the
# `SQLTypeOrder` one re-ran the #77 orientation whitelist through the inner constructor, which
# Base's generic `deepcopy` bypasses — but a frozen `SQLOrder` cannot hold an invalid orientation,
# so there was nothing left to re-validate. It was never a `deepcopy_internal` hook either, so
# `deepcopy(handler)` already went through Base; `test_sqlorder_orientation.jl` now pins that the
# generic path preserves every slot.)
#   - this one — deliberately SHALLOW on `.field`, which `ctes.jl` documents as load-bearing;
#   - `SQLTypeOper` — shares an `SQLObjectHandler` in `values` instead of cloning a whole subquery.
#     Narrower than it reads, and review measured the boundary: `Base.deepcopy(::T)` is not a
#     `deepcopy_internal` hook, so this specialisation applies to a TOP-LEVEL `deepcopy(::OperObject)`
#     only. Reached nested — under an `FObject`, or under an `FExpression` — the generic walk runs
#     instead and the handler IS cloned, where the deleted methods used to keep it shared. Cost, not
#     correctness: `Base.deepcopy_internal(::ModelType, …)` still returns the model itself, so the
#     #157 sharing contract holds through the generic walk (pinned in `test_model_deepcopy.jl` and by
#     the chain testset in `test_f_expression_immutability.jl`);
#   - `WindowSpec` — still a mutable container.
Base.deepcopy(x::SQLTypeField) = SQLField(x.field, x._as, x.custom_as, x.root, x.memo_as)

# `orientation` is interpolated into rendered SQL, so it is whitelisted here (#77) and stored
# uppercase. Single whitelist for every orientation path — the window path
# (_normalize_window_orientation, select_nodes.jl) delegates here with its own context label.
function _normalize_order_orientation(orientation::AbstractString; context::String="ORDER BY")::String
  normalized = uppercase(strip(String(orientation)))
  normalized in ("ASC", "DESC") || throw(QueryBuildError("$(context) orientation must be ASC or DESC, got $(repr(orientation))"))  # refusal-value-ok: an orientation keyword argument
  return normalized
end
# A direction that is no text (`orientation = :desc`) reaches the same refusal, not a `TypeError` from the keyword's
# annotation. A `Symbol` is refused rather than read: one spelling per keyword, as `nulls` takes only a `Symbol`.
_normalize_order_orientation(@nospecialize(orientation); context::String="ORDER BY")::String =
  throw(QueryBuildError("$(context) orientation must be the text \"ASC\" or \"DESC\"; got a value of type $(typeof(orientation))"))

# The `nulls` an `SQLOrder` holds. A `Symbol` is stored as given, and `_nulls_placement` refuses one that is neither
# `:first` nor `:last`; any other type (`nulls = "last"`) is refused here, by its type.
_order_nulls(nulls::Union{Symbol,Nothing}) = nulls
_order_nulls(@nospecialize(nulls)) =
  throw(QueryBuildError("SQLOrder `nulls` must be :first, :last or nothing; got a value of type $(typeof(nulls))"))

# An ORDER BY term. Immutable since #540: it is a value a user constructs and hands in, not a build
# product, and the one path that used to write into it — `last()`'s inversion — constructs the
# reversed term instead (`_invert_order`, execution_read.jl). With no second writer, the inner
# constructor's whitelist below is the only place an orientation is ever set, which is what let
# #540 delete the render-time re-validation in `get_order_query` and the hand-written `deepcopy`.
"""
    SQLOrder(field; orientation = "ASC", nulls = nothing)

A term for `order_by(...)`, and for a window's `order_by`, that says where NULLs land.

- `field`: a column name (`"number"`, or a path such as `"driverid__number"`), a `CTE` or `Joined` reference, or an [`SQLField`](@ref) around an expression. In `order_by`, also a name given in
  `values(...)`; a window reads columns only. A leading `-` is refused: the direction goes in `orientation`.
- `orientation`: `"ASC"` or `"DESC"`, in any case. Anything else, a `Symbol` included, raises `QueryBuildError`.
- `nulls`: `:first` or `:last`, as a `Symbol`; anything else raises `QueryBuildError`. With `nothing`, `order_by` puts NULLs last ascending and first descending, on every engine. A
  window's `order_by` follows each engine's own default instead. SQLite before 3.30 sorts an expression that binds a value with
  its own NULL placement, whatever `nulls` says.

```julia
using PormG.QueryBuilder: SQLOrder

# The highest car number first, and the drivers who have none at the end; `order_by("-number")` puts them first.
M.Driver.objects.values("surname", "number").
    order_by(SQLOrder("number"; orientation = "DESC", nulls = :last)).
    list()
# ORDER BY "number" DESC NULLS LAST
```
"""
struct SQLOrder <: SQLTypeOrder
  # #533 — `SQLTypeField`, not `Union{SQLTypeField,String}`. The String member was admitted and never
  # handled: `get_order_query` read `._as` off it and raised a raw `FieldError` naming an internal
  # slot (#528). The inner constructor now routes every path through `_order_field`
  # (`object_manager.jl`), which NORMALIZES a String into the `SQLField` all four readers require —
  # so the spelling works instead of merely type-checking.
  #
  # #1599 slice C (#1698 phase 2): `SQLField`, not `SQLTypeField`. Every path through `_order_field` already
  # returned an `SQLField` (it is the only concrete `SQLTypeField`, and every other value is refused), so the
  # narrower declaration admits exactly what was stored. An element read at the abstract type made every call
  # on it a run-time dispatch, and in a `juliac --trim` image a call with no compiled target. `SQLField` is
  # defined above, so no definition moves.
  field::SQLField
  order::Union{Integer,Nothing}
  orientation::String
  _as::OptionalString
  # NULL placement for this term (#75): `nothing` = apply the canonical backend-aligned default
  # (ASC → NULLS LAST, DESC → NULLS FIRST); `:first`/`:last` force the placement explicitly.
  nulls::Union{Symbol,Nothing}
  # Inner constructor: every construction path (keyword, positional) passes the orientation
  # whitelist (#77), so an injection-shaped direction never reaches the renderer — and since the
  # struct is immutable (#540), construction is the only time the slot is ever written.
  SQLOrder(field, order, orientation, _as, nulls) = new(_order_field(field), order, _normalize_order_orientation(orientation), _as, _order_nulls(nulls))
end
# `field` is untyped on purpose (#533): an unsupported value must reach `_order_field`'s typed
# refusal, which names the supported spellings, rather than dying as a bare `MethodError` on this
# signature. The `CTE`/`Joined` handles have their own more specific method below, so they still
# take the `desc`-rejecting path.
# #603: `orientation` and `_as` are keyword ANNOTATIONS, which do not convert — they raise
# `TypeError`, outside `PormGError`. Widened here; `_normalize_order_orientation` already took an
# `AbstractString`, and the struct's own slots convert on construction, so the inner constructor
# needs no change. `orientation` and `nulls` carry no annotation at all: the inner constructor refuses a value of another type.
SQLOrder(field; order::Union{Integer,Nothing}=nothing, orientation="ASC", _as::Union{AbstractString,Nothing}=nothing, nulls=nothing) = SQLOrder(field, order, orientation, _as, nulls)
# #509 — a CTE (#444) or joined-copy (#481) column inside an `SQLOrder`. Until this, the keyword
# constructor above was the whole surface and its `field` union excluded both, so
# `SQLOrder(CTE("ev", "seen"))` was a `MethodError` — which is why an `SQLOrder` entry in a window's
# `order_by` had no spelling for a CTE column at all, and why the error message that told users to
# "write CTE(...) instead" prescribed a remedy that did not exist.
#
# The handle is NORMALIZED into the same `SQLField` the fluent `order_by(CTE(...))` builds, not
# stored raw. That is what makes this cheap rather than invasive: all four readers of
# `SQLOrder.field` — `get_order_query`, `_resolve_window_order`, the `_resolve_cte_string_paths`
# order loop and `deepcopy` — already require an `SQLField`. Normalizing here keeps their invariant
# intact, so the widening costs zero consumer changes.
#
# This comment used to claim `._as` and `memo_key` "have no method for anything else". That was
# false for `memo_key`: it was typed `::SQLTypeField` and `SQLTypeOrder <: SQLTypeField`, so it
# accepted an `SQLOrder` and then read a `root` slot `SQLOrder` does not have — a raw `FieldError`
# instead of the MethodError the claim assumed. #508 phase 2 retyped it to `::SQLField` (`memos.jl`),
# which is what makes the sentence true.
#
# `desc = true` is REFUSED, not folded into `orientation`. `SQLOrder` carries the direction itself
# and its `"ASC"` default is indistinguishable from an explicitly passed one, so folding would have
# to silently pick a winner when the two spellings disagree — first-match precedence, which is the
# exact defect class #492/#509 exist to remove. One direction, one slot.
function SQLOrder(field::Union{SQLTypeCTE,SQLTypeJoined}; order::Union{Integer,Nothing}=nothing,
                  orientation="ASC", _as::Union{AbstractString,Nothing}=nothing, nulls=nothing)
  _reject_handle_desc_in_sqlorder(field)
  return SQLOrder(_order_field(field), order, orientation, _as, nulls)
end

#
# SQLObject Objects (main object to build a query)
#

# #26: row-level locking clause carried on a SELECT. `nothing` on the query means no lock;
# a `ForUpdateClause` renders `FOR [NO KEY] UPDATE [NOWAIT|SKIP LOCKED]` on PostgreSQL and
# nothing on SQLite, which has no row-level locking (the read still needs a transaction, #1237).
# Immutable/set-once — the `_select_for_update!` mutator always builds a fresh clause, so it is
# shared by reference on copy.
#
# #169: `of` holds the lock targets AS WRITTEN — `"self"`, a relation path, a `cjoin_on` alias — and
# never reaches the SQL. PostgreSQL's `OF` names a FROM-clause ALIAS, not a table, and PormG's aliases
# are generated during the build, so the targets are resolved to aliases only after it
# (`_lock_target_aliases`); a name stored here is a lookup key and nothing else. Empty = no `OF`.
struct ForUpdateClause
  nowait::Bool
  skip_locked::Bool
  no_key::Bool                 # PostgreSQL: FOR NO KEY UPDATE (weaker lock, allows FK-referencing inserts)
  of::Vector{String}
end

# #484 — one `cjoin(...)` / `on(...)` entry, keyed in `custom_join` by a JOIN PATH on the base model.
#
# Typed rather than an entry in a `Dict{String,Any}` bag, because the bag is what let three writers
# share one keyspace: `_cjoin`/`_on` key by path, `_cjoin_on` keyed by user alias, and every reader
# had to guess which it had found from a tag inside the value (`"no_anchor"`). The type IS the
# namespace now — a reader that wants a path config asks `custom_join` and cannot be handed an
# alias config — so the `isa Dict` / `get(config, "…", nothing) isa T` probes are gone.
#
# Immutable, replace-on-update: `_on` builds a fresh entry and reassigns the key rather than editing
# one in place, which is what #112 was about. Note the limit of that — `filters` is a `Vector`, so an
# entry is only as immutable as what it points at, and `Base.deepcopy(::SQLObjectQuery)` copies that
# vector rather than relying on every future writer to remember not to mutate it.
#
# #977: `filters` holds the conditions AS WRITTEN — guarded, but not prefixed onto the path and not
# `_check_filter`ed. Binding them needs the model the path reaches, which a `cjoin` declared later can
# change (#974), so it happens at build (`_bind_join_conditions!`), never here. A `Pair` is therefore
# a legal element, which `FilterType` (the CHECKED shapes) does not admit.
const JoinCondition = Union{Pair,FilterType}

struct PathJoin
  filters::Vector{JoinCondition}       # ON predicates as written; bound onto the path at build
  field::Union{PormGField,Nothing}     # `cjoin`'s link (its join type folded into `field.how`); `nothing` for an `on()`-only entry
  join_type::Union{String,Nothing}     # explicit `on(join_type = …)` override; `nothing` = derived from the relation (#474)
  link_type::Union{String,Nothing}     # the `join_type` given beside `cjoin(field = …)`, which agrees with the field's: what the query states (#2079)
end
PathJoin(filters, field, join_type) = PathJoin(filters, field, join_type, nothing)

# #484 — one `cjoin_on(...)` entry, keyed in `alias_join` by its USER ALIAS.
#
# Its own map rather than a tagged entry in `custom_join`, because an alias and a join path are
# genuinely different namespaces: while they shared one, a `cjoin_on(alias = "driver")` on a model
# with a ForeignKey named `driver` was absorbed by that FK's join — the alias's predicates
# AND-appended to the FK's ON, its `join_type` adopted, its own join never emitted, and the
# statement left naming a range variable it never declared. The two relations render under
# different SQL aliases, so SQL has no conflict; the collision was ours. Same move #474 made for
# CTE names. (#479 refused its overlap instead, correctly — there SQL itself merges the namespaces.)
struct AliasJoin
  target::PormGModel                   # resolved once at declaration (was a model NAME re-looked-up at three render sites)
  filters::Vector{FilterType}          # the ENTIRE ON clause — no equi-anchor is emitted (#45)
  join_type::String                    # normalized; "INNER" by default
end

# Each element at its concrete type (`_filter_node`, #1698 phase 2), into a vector of the slot's own type.
function Base.deepcopy(filter::Vector{FilterType})
  return FilterType[deepcopy(_filter_node(f)) for f in filter]
end
# `OperObject` (defined below; the only `SQLTypeOper`), read through its accessors (#1599 round 10). The
# values are shared, not copied, when they are a queryset; the typed clone of the whole handler is #1684.
function Base.deepcopy(oper::SQLTypeOper)
  @pormg_debug false
  values = _oper_literal(oper)
  return OperObject(
    operator=oper.operator,
    values=values isa SQLObjectHandler ? values : deepcopy(values),
    column=deepcopy(_oper_column(oper))
  )
end


#
# SQLTypeQ and SQLTypeQor Objects
#

"""
Mutable struct representing an SQL operator object for using in the filter and annotate.
That is a internal function, please do not use it.

# Fields
- `operator::String`: the operator used in the SQL query.
- `values::Union{String, Integer, Bool}`: the value(s) to be used with the operator.
- `column::ColumnPart`: the left-hand side — an `SQLTypeField`, or an `SQLTypeFunction` over one.

"""
@kwdef struct OperObject <: SQLTypeOper
  operator::String
  # `Base.UUID` appears on BOTH arms (#411): the vector arm so `uid__@in` can hold a list, and the
  # scalar arm so `filter("uid" => uuid)` can hold one value. Widening only the vector arm left plain
  # equality on a UUIDField raising a `convert` MethodError — an untyped error on the most ordinary
  # spelling there is, which is precisely what this pair of issues exists to remove.
  # `AbstractVector{UInt8}` on the vector arm (#466): a `blob__@in` list holds one `Vector{UInt8}`
  # per member. A scalar `"blob" => bytes` comparison is spelled the obvious way since #596 and needs
  # no widening here — a flat `Vector{UInt8}` already satisfies `Vector{T} where T<:Number`. The two
  # are distinguishable by type, which is what lets the parse ladder admit the scalar without knowing
  # the field: `Vector{Vector{UInt8}}` is a membership list, `Vector{UInt8}` is one payload. Whether
  # the column can actually hold bytes is decided at RENDER, where the field is known — see the
  # `_is_binary_field` guard in `_get_filter_query(::SQLTypeOper, …)`.
  # `SubqueryObject` (#926): a scalar subquery compared as one value — `filter("grid" => Subquery(…))`.
  # Its consumer is the `SubqueryObject` arm of `_get_filter_query(::SQLTypeOper, …)`.
  values::Union{String,Number,Bool,Dates.TimeType,Dates.Period,Dates.CompoundPeriod,Base.UUID,SQLObjectHandler,SQLTypeF,SQLTypeFunction,SQLTypeCTE,SQLTypeJoined,SubqueryObject,Vector{T}} where T<:Union{Missing,String,Dates.TimeType,Dates.Period,Dates.CompoundPeriod,Number,Bool,SQLTypeF,Base.UUID,AbstractVector{UInt8}}
  column::ColumnPart
end
# `OP` is internal (#202): unexported, undocumented, and the string-lookup form (`"field__@op" =>
# value`) is the public way to write an operator predicate. The `SQLTypeFunction` arms exist for
# PormG's own composite transforms — `Y_Q` / `Y_QUAD` (functions.jl), the year-qualified
# `@yyyy_q` / `@yyyy_quad` labels — build `When(OP(MONTH(x), "<=", N))` — and a function column renders only where the filter path can name
# a formatter: the `PormGTypeField` functions (EXTRACT, EXTRACT_DATE = `ToChar`, COUNT). Any other function column,
# and any aggregate or window column in a WHERE predicate, is refused at render with a
# `QueryBuildError` naming the alias / suffix spelling (#537) rather than the raw `FieldError` it
# used to be. Do not widen the arms without a consumer: `test_op_function_column.jl` pins both the
# served set and the refusals.
# #603: `AbstractString` on both the column and the operator. `SQLField(String(column))` because
# `FieldPart`'s string member is `String` — widening the signature without converting only moves the
# `MethodError` into `SQLField`. The `SQLTypeFunction` arms are disjoint from `AbstractString`, so
# there is no ambiguity.
OP(column::AbstractString, value) = OperObject(operator="=", values=value, column=SQLField(String(column)))
OP(column::SQLTypeFunction, value) = OperObject(operator="=", values=value, column=column)
OP(column::AbstractString, operator::AbstractString, value) = OperObject(operator=String(operator), values=value, column=SQLField(String(column)))
OP(column::SQLTypeFunction, operator::AbstractString, value) = OperObject(operator=String(operator), values=value, column=column)
# #920: an `F` expression on the left raised a raw `MethodError`. Refused rather than accepted, because
# the comparison operators already ARE the `F` predicate API, so an `OP` arm would be a second spelling
# of a predicate that exists, on a constructor that is internal. The message names the one to use.
OP(column::SQLTypeF, value) = throw(_op_expression_column(column, "="))
OP(column::SQLTypeF, operator::AbstractString, value) = throw(_op_expression_column(column, String(operator)))
_op_expression_column(column, operator::String) = QueryBuildError(
  "\e[4m\e[31mOP(::$(nameof(typeof(column))), \"$(operator)\", …)\e[0m — `OP` takes a field path, not an " *
  "`F` expression. Compare the expression directly, e.g. \e[4m\e[32mfilter((F(\"grid\") + 1) > 2)\e[0m, " *
  "or write a lookup pair, e.g. \e[4m\e[32mfilter(\"grid__@gt\" => 2)\e[0m (#920).")

@kwdef mutable struct QObject <: SQLTypeQ
  filters::Vector{FilterType} # filters to be used in the query
end
function Base.deepcopy(q::QObject)
  return QObject(filters=deepcopy(_q_terms(q)))
end

@kwdef mutable struct QorObject <: SQLTypeQor
  or::Vector{FilterType} # filters to be used in the query
end
function Base.deepcopy(q::QorObject)
  return QorObject(or=deepcopy(_q_terms(q)))
end

function Base.push!(q::SQLTypeQ, x...)
  for v in x
    if isa(v, Pair)
      push!(_q_terms(q), _check_filter(v))
    elseif isa(v, FilterType)
      push!(_q_terms(q), _check_filter_node(v))   # #863
    else
      throw(FilterError("Invalid argument: a $(typeof(v)); please use a pair (key => value) or a Q/Qor/OP object."))
    end
  end
  return q
end

function Base.push!(q::SQLTypeQor, x...)
  for v in x
    if isa(v, Pair)
      push!(_q_terms(q), _check_filter(v))
    elseif isa(v, FilterType)
      push!(_q_terms(q), _check_filter_node(v))   # #863
    else
      throw(FilterError("Invalid argument: a $(typeof(v)); please use a pair (key => value) or a Q/Qor/OP object."))
    end
  end
  return q
end


"""
    Interval(period)
    Interval(duration_string)

Explicit duration wrapper for F-expression date arithmetic (#25). Holds a Julia
`Dates.Period` / `Dates.CompoundPeriod`, or parses a portable time-duration string
(`"HH:MM:SS(.fff)"`, `"M:SS"`, or bare seconds) into a time-only `CompoundPeriod`.

`Interval(...)` is interchangeable with a bare period wherever date arithmetic is used —
`F("date") + Interval(Month(1))` is identical to `F("date") + Month(1)`. The string form is
the escape hatch for time-based intervals: `F("logged_at") + Interval("01:30:00")`.

As a bound literal it is the period too (#1867): `Value(Interval(Month(1)))`, a filter value (also
in an `@in` list or an `@range` pair), a `Case` branch or a `Value` function operand binds the period
it wraps, with the cast the bare period gets. A comparison operator (`F("x") > Hour(1)`) and a field
write take only the bare period.

Note: the name is shared with the `Intervals.jl` ecosystem — if you also `using Intervals`,
disambiguate as `PormG.QueryBuilder.Interval`.
"""
struct Interval
  period::Union{Dates.Period, Dates.CompoundPeriod}
end

# Parse a portable time-duration string into a time-only CompoundPeriod (Hour+Minute+Second
# [+sub-second]). Reuses the DurationField normalizer so accepted input formats stay identical,
# then rebuilds the period directly WITHOUT `canonicalize` (which would roll >=24h into days and
# >=7d into weeks — surprising for a time duration and would break the portable time-only guarantee).
function _parse_time_string_to_compoundperiod(s::AbstractString)::Dates.CompoundPeriod
  normalized = Models._normalize_duration_string(s)  # -> "±HH:MM:SS(.fff)", minutes and seconds folded
                                                     # (#891: bare "120" is "00:02:00"); hours may exceed 2 digits
  m = match(r"^(-?)(\d+):(\d+):(\d+)(?:\.(\d+))?$", normalized)
  m === nothing && throw(InvalidValueError("Interval: could not parse the duration", :format))
  sign = m.captures[1] == "-" ? -1 : 1
  parts = Dates.Period[Hour(sign * parse(Int, m.captures[2])),
                       Minute(sign * parse(Int, m.captures[3])),
                       Second(sign * parse(Int, m.captures[4]))]
  frac = m.captures[5]
  if frac !== nothing
    nanos = parse(Int, rpad(frac, 9, '0')[1:9])  # fractional seconds -> nanoseconds
    push!(parts, Nanosecond(sign * nanos))
  end
  return Dates.CompoundPeriod(parts)
end

Interval(s::AbstractString) = Interval(_parse_time_string_to_compoundperiod(s))

# #564 — the kind a rendered temporal expression EVALUATES TO, carried alongside its SQL text.
# `nothing` means "not a temporal expression, or one this build cannot type"; both consumers
# (the SQLite wrapper choice and the literal binder) treat it as "no representation to honour",
# which is what they did before the render carried a kind at all. Django's name for this is the
# expression's `output_field`.
const TemporalKind = Union{CanonicalType, Nothing}

# #881 — an interval INSIDE a SQLite expression, as an integer number of milliseconds. SQLite has no
# interval type, so a stored interval is text (`HH:MM:SS`), and text neither orders nor adds like a
# duration. A computed interval is therefore carried as milliseconds while the expression is built,
# and becomes the text once, where its SQL leaves the expression tree (`_finalize_render`).
#
# A kind of its own, not a `CanonicalType`: it is a representation of the query being built, never
# of a stored column, so the value-representation table must not be able to answer for it, and
# `TemporalKind` keeps meaning "a kind a reader or a binder can act on". Every signature typed
# `TemporalKind` (the binder's `left_kind`, `projection_kinds`) is a guard that fails loudly if one
# ever escapes the renderer.
struct _IntervalMs end
const _RenderKind = Union{TemporalKind, _IntervalMs}

# Duration operands accepted by F-expression +/- date arithmetic (#25).
const _DurationOperand = Union{Dates.Period, Dates.CompoundPeriod, Interval}

# A date or timestamp LITERAL as a side of date arithmetic: the right of `-` since #814
# (`F("date") - Date(2009, 3, 1)`), and the left of `-` since #1549 (`Date(2009, 3, 29) - F("date")`).
# Here rather than in `operators.jl` because `FExpression.field_name` below admits it.
const _TemporalLiteral = Union{Dates.Date, Dates.DateTime, TimeZones.ZonedDateTime}

# ── The operand vocabulary, named ONCE (#533) ────────────────────────────────
#
# `_CompareOperand` (the comparison SIGNATURE) and `FExpression.operand` (the STORAGE slot) have to
# admit the same types, and until now each spelled its own list. Keeping two lists in step is the
# defect #494 was: the signature accepted `Date`/`DateTime` while the slot did not, so
# `F("date") == Date(2020,1,1)` died in `convert` naming an internal union. `test_f_date_operands.jl`
# has been asserting the two agree, by hand.
#
# They were spelled twice for a real reason, not carelessness: `_CompareOperand` names `FExpression`,
# and `FExpression.operand` would name `_CompareOperand` — a cycle. The slot reached for the ABSTRACT
# `SQLTypeF` to break it, and that is what silently admitted `OuterRefObject` (the other `SQLTypeF`
# subtype), which no `_set_update_query_operand` arm handles: it fell to the terminal `else` and was
# bound RAW as a parameter. Measured on origin/main: `PARAMS: Any[OuterRefObject("id")]`.
#
# The cycle breaks by naming the NON-circular halves here and composing on both sides. A struct may
# name itself in its own field types, so `FExpression` appears directly instead of through `SQLTypeF`,
# and the admission is a named seam again — the rule `CTEReference` and `JoinedReference` already follow.
#
# What the literal half holds, and the rule for adding to it (#536): a member is a SCALAR whose
# comparison binds — through the ROOTED COLUMN's own formatter — the same bytes the pair spelling
# `filter("col" => value)` binds, and `test_f_date_operands.jl`'s oracle table (`_FD_ORACLE_ROWS`)
# proves that per member, on both backends. The consumer half is the literal arm of
# `_set_update_query_operand` (`expression_render.jl`): it resolves the LEFT column with
# `_operand_column_field` and runs the value through that column's formatter, exactly as
# `_get_filter_query(::SQLTypeOper)` does for a pair. The three temporal members take the
# `_format_date_operand` arm beside it, which adds the DATE-vs-TIMESTAMP promotion.
#
# The arm is keyed by the COLUMN, not by the value's Julia type — that is what closed #536's two
# defects at once. `Float64` WAS a member and bound the raw Julia value where the pair path bound
# `format_number_sql`'s string; `Base.UUID` and `Dates.Time` had working formatters and were never
# admitted, so `F("uid") == uuid` fell through to `Base.==` and yielded a bare `Bool`. `Float16` /
# `Float32` / `Float64` rather than `Float64` alone for the same reason — `Float32` was the
# bare-`Bool` row in the issue's table — and rather than `AbstractFloat`, because those three are
# exactly the floats `format_number_sql` has a method for: a `BigFloat` member would type-check and
# then die inside the formatter (the #533 class, one level down), where a non-member is refused at
# the operator with a typed error.
#
# Deliberately out: `Decimals.Decimal`, `BigFloat` and other `Number`s (no formatter method or no
# oracle row, so no proof they bind identically — add both first), `Vector{UInt8}` and JSON (their
# scalar value is itself a collection, the trap `_format_filter_value` singles out, and neither has
# comparison semantics). Any other type is refused AT THE OPERATOR by `_unsupported_compare_operand`
# (`error_funnels.jl`) rather than left to `Base.==`; see the catch-all methods below
# `_CompareOperand` in `operators.jl`.
#
# Adding a member is still two halves: the union here AND an oracle row in `test_f_date_operands.jl`.
# The testset that walks `Base.uniontypes(_CompareLiteral)` fails on a member with no row, which is
# what keeps this comment a rule rather than a list.
#
# #814 added `Dates.Period` and `Dates.CompoundPeriod`, for `(F("ts") - F("other_ts")) > Hour(1)` and
# `F("duration") == Minute(90)`: the column (or the difference) is an interval, and the literal binds
# through `format_duration_sql`, as the pair `filter("duration" => Minute(90))` does. This is not the
# conflation #494 was about — the #25 ARITHMETIC operands (`_DurationOperand`) still are not this
# union, and `Interval` is not in it. A duration against anything that is not an interval is refused
# by the literal arm with a `QueryBuildError`, rather than reaching a formatter with no method for it.
#
# #1908 names the vocabulary minus `String` (`_CompareLiteralNonText`): a literal on the LEFT of an `F` comparison
# takes it, beside a method on `::AbstractString`, which a union holding `String` would make ambiguous (the #603
# trap in `operators.jl`). Composed here, so the two cannot drift apart.
const _CompareLiteralNonText = Union{Integer,Float16,Float32,Float64,Base.UUID,Dates.Time,Dates.Date,Dates.DateTime,
                                     TimeZones.ZonedDateTime,Dates.Period,Dates.CompoundPeriod}
const _CompareLiteral = Union{_CompareLiteralNonText,String}
const _ColumnHandle   = Union{SQLTypeCTE,SQLTypeJoined}
# #926 — the third kind of operand: a scalar `Subquery(...)`, one value per row like a column handle,
# but rendered as `(SELECT …)` with its own bound values — the filter-position render
# (`_get_filter_query(::SubqueryObject)`), the one the pair spelling `"grid" => Subquery(…)` takes, so
# `F("grid") == Subquery(…)` renders the same SQL. Composed into both sides, like the other two:
# `FExpression.operand` below and `_CompareOperand` in `operators.jl`.
const _SubqueryOperand = SubqueryObject

# Carrier for an F reference and any arithmetic built on top of it. Users construct it through
# `F(field_name)` (documented below) and the Base.:+/-/*// overloads in `operators.jl`; the struct
# itself is internal.
@kwdef struct FExpression <: SQLTypeF
  # #481: `SQLTypeJoined` so a joined-copy reference can be the LEFT side of a comparison
  # (`Joined("d","driverid") == F("driverid")`). It renders through `_set_update_query`, the same
  # seam a `String` field_name uses.
  # #533: `FExpression`, not the abstract `SQLTypeF` — see the operand-vocabulary note above. The
  # abstract spelling also admitted `OuterRefObject`, which no renderer arm handles.
  # #1476: a number on the LEFT of `-` or `/` (`10 - F("grid")`) is the node's left side.
  # #1529: `SQLTypeCTE` so a CTE column handle can be the LEFT side of a comparison
  # (`CTE("g", "v") == 5`), rendered through the same `_set_update_query(::CTEReference)` seam an
  # UPDATE value takes. Only the comparison methods in `operators.jl` build one: a `CTEReference`
  # takes no arithmetic.
  # #1549: a date or timestamp literal on the LEFT of `-` (`Date(2009, 3, 29) - F("date")`), kept on
  # the left as #1476 keeps a number: `d - f` does not commute.
  # #1553: a duration on the LEFT of `-` or `/` (`Hour(1) - F("time")`, `Minute(3) / F("lap")`), an
  # interval value, for the same reason. `+` and `*` commute and never put one here.
  field_name::Union{String,Integer,Float64,_TemporalLiteral,_DurationOperand,FExpression,SQLTypeFunction,SQLTypeJoined,SQLTypeCTE}
  operation::OptionalString = nothing  # +, -, *, /, etc.
  # Composed from the named halves above, so this slot and the `_CompareOperand` signature cannot
  # drift apart: widening one widens both, by construction rather than by a test that checks.
  #
  # `_DurationOperand` is the other half and is NOT part of `_CompareOperand`: those are the operands
  # #25 added for date ARITHMETIC (`F("seen") + Day(1)`), not for comparison. Conflating the two was
  # the whole of #494. `SQLTypeFunction` came for arithmetic (`F("x") * Sum("y")`); since #1514 its two
  # members, `FObject` and `WindowFunction`, are comparison operands too, named in `_CompareOperand`.
  operand::Union{_CompareLiteral,_ColumnHandle,_SubqueryOperand,_DurationOperand,SQLTypeFunction,FExpression,Nothing} = nothing
  function_name::String = "F"
  column::Union{String,SQLTypeField,Vector{String}} = ""
  aggregate::Bool = false
  _as::OptionalString = nothing
  kwargs::Dict{String,Any} = Dict{String,Any}()
end

"""
    F(field_name::AbstractString) -> FExpression

Reference a **database column** rather than a Julia value (the Django `F()` equivalent). The
comparison or arithmetic happens inside SQL, so no data is pulled into Julia and the update stays
a single atomic statement.

`F` expressions support `+`, `-`, `*` and `/` against constants, other `F`s and SQL functions.
`+` and `-` additionally accept a `Dates` period or an [`Interval`](@ref), for date arithmetic. A
period is also an interval value (#1553): `*` scales one by a number (`F("lap") * Second(90)`, either
way round), `/` divides one written first (`Minute(3) / F("lap")`), and `-` takes one beside an
interval on either side (`F("time") - Second(1)`, `Minute(4) - F("time")`), as `+` does
(`F("time") + Second(1)`). A number divided by a period is refused.

```julia
# Field-to-field comparison — grid position worse than finishing position
query = M.Result.objects.filter(F("grid") > F("positionorder"))

# Arithmetic projection, computed by the database
query = M.Result.objects
query.values("resultid", "adjusted" => F("points") * 2)

# Atomic update against the column's current value (no read-modify-write race)
M.Result.objects.filter("resultid" => 1).update("points" => F("points") + 1)

# Field-to-field update
M.Result.objects.filter("resultid" => 1).update("position" => F("positionorder"))
```

Prefer a plain lookup when the predicate compares against a *scalar*: write
`filter("points__@gt" => 20)`, not `filter(F("points") > 20)`.

Every operator builds a **new** expression and leaves its operands untouched, so one handle can be
bound to a name and reused across as many predicates as you like:

```julia
pts = F("points")
M.Result.objects.filter(pts > 10, pts < 25)   # two independent predicates on the same column
```

See also [Field Expressions](read/field_expressions.md).
"""
function F(field_name::AbstractString)
  # #603: `AbstractString` so a `SubString` out of `split(query_string, "=")` dispatches, then
  # normalized ONCE here — `FExpression.field_name` and `.column` are `String`-typed, and a
  # `Union{String,...}` slot without `Nothing` has no `convert` fallback, so an un-normalized view
  # would die one frame deeper with a raw `MethodError`. `String(x)`, not `string(x)`: `string` is
  # the identity for a `LazyString` (measured in #598).
  normalized_name = String(field_name)
  return FExpression(
    field_name=normalized_name,
    function_name="F",
    column=normalized_name
  )
end

# `FExpression`'s two sides, as the build and render read them (#1599 layer 5). The slots stay as they are
# declared: both are unions over open families (`Integer`, `Dates.Period`, `SQLTypeFunction`, …), so no
# closed set of concrete types covers them, and narrowing one would refuse a value the operators accept.
# A value read from the slot at that union made every call on it a run-time dispatch, even to a callee with
# one method, and it stopped the call splitting over its other arguments too (the instruction's
# connection, itself a union): in a `juliac --trim` image, a call with no compiled target. Read through
# these accessors, a side is one untyped value (`Base.inferencebarrier`): a callee with one method takes it
# `@nospecialize` and the call is static, a callee with several goes through a closed walk with one arm per
# method (`_is_bare_column_any`, `_infer_kind_any`, …), and an `isa` test narrows it as before (#1735).
# The writers (the constructors, `deepcopy`) and the walks #1773 closed read the slots directly.
"""
    _fexpr_left(v::FExpression)
    _fexpr_right(v::FExpression)

The left side (`field_name`) and the right side (`operand`) of `v`, untyped, so a call on either is
static when its callee takes it `@nospecialize`. See the note above.
"""
_fexpr_left(v::FExpression) = Base.inferencebarrier(v.field_name)
_fexpr_right(v::FExpression) = Base.inferencebarrier(v.operand)
# Arithmetic operations for F expressions
# Aggregate propagation helper: result is aggregate if any operand is aggregate
_is_agg(f::FExpression) = f.aggregate
_is_agg(f::SQLTypeFunction) = f.aggregate
_is_agg(::Any) = false

# #702 — the flag a WRAPPING constructor sets: does any argument hold an aggregate?
#
# `aggregate` is stored on the node, and three readers trust it without looking inside: the GROUP BY
# decision in `get_select_query`, the HAVING routing (`_aggregate_alias_leaf`, #692) and the
# `update()`/`delete()` refusals. So a wrapper that leaves it `false` over an aggregate argument
# does not merely mislabel itself — `Coalesce(Sum("points"), Value(0))` projected with no GROUP BY,
# and SQLite answered with ONE row for the whole table. Only the numeric wrappers and `F`
# arithmetic propagated it; every constructor that wraps an argument now asks this instead.
#
# The flag answers only what the node can see when it is BUILT. A condition that names an alias
# (`When("total__@gte" => 100)` over `"total" => Sum(…)`) holds the name, not the aggregate, so the
# build-time readers — GROUP BY and the two HAVING routings — ask `_resolved_agg` (projection_types.jl,
# #722), which adds the aliases a projection reads. The `update()`/`delete()` refusals still read the
# node: an alias can only be read beside the projection that defines it, which they already refuse.
# So does `.aggregate()` (execution_read.jl), which checks each pair before any projection exists to read:
# `aggregate("t" => Sum(…), "big" => Case([When("t__@gte" => 1, …)]))` is refused with "must be an
# aggregate function". That is a loud over-refusal, never wrong SQL — an aggregate over another
# aggregate's alias is a feature of its own, not this flag's business.
#
# It looks through the containers an argument can arrive in: a `Vector` (the variadic wrappers), an
# operator (a `When` condition), and `Q`/`Qor` (a `When` condition too). Concrete types on purpose —
# each is the only subtype of its abstract parent. The depth cap is the one `_guard_no_handle`
# (`join_conditions.jl`) keeps for the same reason: `push!(q, q)` on a `Q` is a user-buildable cycle.
#
# #1599 layer 4: one compiled body (`@nospecialize`), so a call on an abstract slot or a `Vector{Any}`
# element is static — the walk has one method, so the argument's type is all a call needs (#1735). The
# vector is walked with a loop rather than `any(v -> …, x)`, which Base compiles with the closure widened
# to `Function` and then calls dynamically; the order and the short-circuit are `any`'s. `@noinline`, so
# every call reaches that one body: inlined into a caller that knows the argument's type, the recursion
# became calls on specialized instances that `juliac` does not compile (an "unresolved invoke").
@noinline function _holds_agg(@nospecialize(x), depth::Int = 0)::Bool
  depth > 32 && return false
  x isa AbstractVector && return _any_in_vector(_holds_agg, x, depth + 1)
  x isa OperObject && return _holds_agg(_oper_column(x), depth + 1) || with_oper_value_node(_holds_agg, x, false, depth + 1)
  x isa Union{QObject,QorObject} && return _holds_agg(_q_nodes(x), depth + 1)   # #1698 phase 2: the closed view
  return _is_agg_any(x)
end
_any_agg(args...)::Bool = any(_holds_agg, args)

# `f(v, args...)` over the elements of a vector a node walk meets, in order, `true` at the first `true`:
# `any(v -> f(v, args...), x)` (#1599 layer 4). An unspecialized walk sees the vector as `AbstractVector`,
# whose `iterate` dispatches at run time, so the vectors the query state holds are named here: the
# wrappers' argument lists, the `Q`/`Qor` term view, the comparison value lists, a window's partition and
# order parts, `FObject.column`'s lists, and a query's projection (`SQLObjectQuery.values`, which
# `count()` and `exists()` ask `_contains_agg` about). Any other vector takes the same loop through one
# dynamic call, behind `@noinline`.
function _any_in_vector(f::F, @nospecialize(x::AbstractVector), args::Vararg{Any,N})::Bool where {F,N}
  x isa Vector{Any} && return _any_in(f, x, args...)
  x isa QTermView && return _any_in(f, x, args...)
  x isa Vector{ProjectionNode} && return _any_in(f, x, args...)
  x isa Vector{WindowFunction} && return _any_in(f, x, args...)
  x isa Vector{FExpression} && return _any_in(f, x, args...)
  x isa Vector{OuterRefObject} && return _any_in(f, x, args...)
  x isa Vector{WindowPartitionPart} && return _any_in(f, x, args...)
  x isa Vector{WindowOrderPart} && return _any_in(f, x, args...)
  x isa Vector{SQLType} && return _any_in(f, x, args...)
  x isa Vector{SQLTypeFunction} && return _any_in(f, x, args...)
  x isa Vector{FObject} && return _any_in(f, x, args...)
  x isa Vector{String} && return _any_in(f, x, args...)
  return _any_in_other(f, x, args...)
end
function _any_in(f::F, xs, args::Vararg{Any,N})::Bool where {F,N}
  for v in xs
    f(v, args...) && return true
  end
  return false
end
# Unspecialized in `f` too: one compiled body for every walk, holding the one dynamic call.
@noinline _any_in_other(@nospecialize(f), @nospecialize(xs), args::Vararg{Any,N}) where {N} = _any_in(f, xs, args...)::Bool

# `<: SQLTypeF` on purpose, and — unlike `CTEReference` / `JoinedReference` below — every union the
# abstract type reaches is a place an outer-row reference is legitimate SQL: the ~18 scalar-function
# signatures in `functions.jl` and `WindowColumnPart` (`Lower(OuterRef("surname"))`,
# `Lag(OuterRef("id"), over = …)` inside a correlated subquery). #535 gave the build side the one
# consumer it lacked (`_check_function(::OuterRefObject)`, build_helpers.jl); the render side always
# resolved it against `instruc.outer` or refused with `QueryBuildError`. The ONE union it must not
# reach is `FExpression.operand` — `F("a") == OuterRef("b")` has no render arm and would bind the
# handle RAW — which is why that slot names `FExpression` rather than `SQLTypeF` (#533).
@kwdef struct OuterRefObject <: SQLTypeF
  field_name::String
end

"""
    OuterRef(field_name::AbstractString) -> OuterRefObject

Reference a column of the **enclosing** query from inside a subquery — the correlation that turns
an independent child query into a per-outer-row one. Use it inside the query you hand to
[`Exists`](@ref) or [`Subquery`](@ref).

```julia
# "did this driver set a lap under 90 s in this race?" — both columns come from the outer row
fast_laps = M.Lap_times.objects.filter(
    "raceid"             => OuterRef("raceid"),
    "driverid"           => OuterRef("driverid"),
    "milliseconds__@lte" => 90_000,
)

query = M.Result.objects.filter(Exists(fast_laps))
```

`OuterRef("pk")` resolves to the outer model's primary key, so a correlation does not have to
name the column: `filter("driverid" => OuterRef("pk"))` against an outer `M.Driver` query.

It binds to the **immediately enclosing** query, as Django's does. A subquery nested inside another
subquery — in a filter, a projection, a `When` or a join condition — correlates to the subquery
around it, never further out (#938). Reaching two levels up (Django's `OuterRef(OuterRef(…))`) is
not supported, and raises `QueryBuildError`. That holds when both enclosing levels have the column,
without a warning (#952): to use the outer value further in, correlate the middle query on it, and
the inner reference carries it down.

Used outside an `Exists`/`Subquery` build there is no outer query to bind to, so an `OuterRef`
there raises `QueryBuildError` — wrapped in a function or not.

An outer column may be wrapped in a scalar function or a window column inside the correlated query
— `Lower(OuterRef("surname"))`, `Cast(OuterRef("driverid"), "text")`, `Lag(OuterRef("driverid"),
over = …)` — and resolves against the outer row exactly as the bare reference does.

Correlate on a base column of the outer model. A joined path (`OuterRef("constructorid__name")`)
adds a join to the outer query and is outside the validated surface.
"""
function OuterRef(field_name::AbstractString)
  normalized = String(field_name)
  isempty(normalized) && throw(QueryBuildError("OuterRef requires a non-empty field name"))
  return OuterRefObject(field_name=normalized)
end
# #938: Django's two-levels-up spelling. Without this arm it was a raw `MethodError`; the docs name the
# spelling, so a reader arriving from Django will try it.
OuterRef(::OuterRefObject) = throw(QueryBuildError(
  "OuterRef(OuterRef(…)) is not supported: an OuterRef binds the immediately enclosing query only, so a " *
  "nested subquery correlates to the subquery around it (#938). Correlate each level on the one around it."))

#
# The closed node sets of the query state (#1698 phase 1, #1599 I4)
#
# The slots the query state keeps its nodes in used to be typed by the abstract `SQLType*` families
# (`Kernel.jl`), so every element read out of one was abstract: one dynamic dispatch per call under the
# JIT, and in a `juliac --trim` image a call with no compiled target, which raised a `MethodError` at run
# time (round 4 of #1600: `==(::Any, "*")` in `_reject_duplicate_projection_names`). Each slot now names
# the concrete node structs it can hold, and its readers take an element through one walk: a closed set
# of `isa`s, so each branch is a static call. The shape is `with_pool`'s (#1622), #1604's `AnyField` and
# #1605's `ReadParser`.
#
# The sets are what the writers store (the `values()`/`filter()` builders in `object_manager.jl`, the CTE
# view in `ctes.jl`, `get_parameter`), not narrowed: `FilterNode` is every concrete member `FilterType`
# admits. A node struct a builder or a renderer adds later joins its union AND its walk;
# `test/unit/test_trim_shape_pins.jl` reads both and fails on a concrete subtype that is in neither.
#
# Phase 2 (#1698), still abstract: `SQLObjectQuery.order` (`SQLTypeOrder`, read through
# `with_order_terms` below the struct, #1599 slice C) and the recursive fields inside the nodes (`QObject.filters`,
# `QorObject.or`, `FObject.column`, `FExpression`'s operands, `OperObject.column`/`values`, `SQLField.field`).
# A field of a recursive node cannot name a struct defined after it, so those keep `FilterType`/`FieldPart`
# until their own walk. `SQLOrder.field` is closed: `SQLField` (slice C).

# `SQLObjectQuery.values`: a column or expression (`SQLField`) or a `Value(x)` literal (`SQLText`).
# `InstructionObject.select` holds the rendered projections, always `SQLField`.
const ProjectionNode = Union{SQLText,SQLField}
# `SQLObjectQuery.filter`: a predicate, a `Q`/`Qor` group, a bare boolean `F(...)` (#863), an `OuterRef`
# (rendered against the enclosing query) or an `Exists`.
const FilterNode = Union{OperObject,QObject,QorObject,FExpression,OuterRefObject,ExistsObject}

# The walks take a `Vararg` tail rather than a closure, as `with_pool` does: a caller passes a top-level
# function and its arguments, so nothing is captured and nothing can be boxed (#1693). `Vararg{Any,N}`,
# not a bare `args...`, so the tail is specialized and the splat into `f` is static.
"""
    with_projection_node(f, node, args...) -> f(node, args...)

`f(node, args...)` with `node` at its concrete type, for an element of `SQLObjectQuery.values`
(`ProjectionNode`). Any other value raises a `MethodError` naming `f` and the value (`_unlisted_node`).
"""
function with_projection_node(f::F, @nospecialize(node), args::Vararg{Any,N}) where {F,N}
  node isa SQLField && return f(node, args...)
  node isa SQLText && return f(node, args...)
  return _unlisted_node(f, node, args...)
end

"""
    with_filter_node(f, node, args...) -> f(node, args...)

`f(node, args...)` with `node` at its concrete type, for an element of `SQLObjectQuery.filter`
(`FilterNode`). Its six members are past inference's union-splitting limit, so a call on an element
that does not go through here dispatches at run time. Any other value raises a `MethodError` naming
`f` and the value (`_unlisted_node`).
"""
function with_filter_node(f::F, @nospecialize(node), args::Vararg{Any,N}) where {F,N}
  node isa OperObject && return f(node, args...)
  node isa QObject && return f(node, args...)
  node isa QorObject && return f(node, args...)
  node isa FExpression && return f(node, args...)
  node isa OuterRefObject && return f(node, args...)
  node isa ExistsObject && return f(node, args...)
  return _unlisted_node(f, node, args...)
end

# `QObject.filters` / `QorObject.or` (#1698 phase 2, #1599 slice B): the terms of a `Q` / `Qor` group. The
# slots stay `Vector{FilterType}`, a union of four abstract families and `ExistsObject`: both structs are
# defined before `FExpression`, `OuterRefObject` and `ExistsObject`, so closing them waits on a reorder of
# this file. Their readers go through a closed view instead. An element read at `FilterType` made every call
# on it a run-time dispatch, and in a `juliac --trim` image a call with no compiled target; at `FilterNode`,
# every concrete member the families have (`test_trim_shape_pins.jl` checks the two agree), a call splits
# statically whether the callee has one method or many (`code_typed` on 1.13: a five-method callee gets six
# `:invoke`s, and a member with no method becomes `Core.throw_methoderror`, the `MethodError` the dispatch
# raised), so no walk is needed (#1735).
#   - `_q_nodes(q)` is the view readers take: an `AbstractVector{FilterNode}` over the slot, so it goes
#     wherever the vector went (a walker's `AbstractVector` arm, `any`, `foreach`, a comprehension) with
#     the same elements, order and depth counting, each element at its concrete type.
#   - `_q_terms(q)` is the slot itself, for the writers (`push!`, a term replaced in place, a copy).
#   - `_filter_node(x)` narrows one element read some other way.
"""
    _filter_node(x::FilterType) -> FilterNode

An element of a `Q`/`Qor` term vector at the closed set, so a call on it splits over the six concrete
members. A value outside it (a subtype of the abstract families that PormG does not define) raises a
`MethodError` naming `_filter_node` and the value (`_unlisted_node`), the error class a dispatch with no
method raised, as the slot walks refuse an outsider (#1698).
"""
function _filter_node(x::FilterType)::FilterNode
  x isa FilterNode && return x
  return _unlisted_node(_filter_node, x)
end

"""
    QTermView <: AbstractVector{FilterNode}

A read-only view of a `Q`/`Qor` term vector whose elements are `FilterNode` (`_q_nodes`). It prints
differently from the slot (`Union{ExistsObject, …}[…]`), so never interpolate a view into a message, an error
or a log.
"""
struct QTermView <: AbstractVector{FilterNode}
  terms::Vector{FilterType}
end
Base.size(v::QTermView) = size(v.terms)
Base.IndexStyle(::Type{QTermView}) = IndexLinear()
Base.@propagate_inbounds Base.getindex(v::QTermView, i::Int)::FilterNode = _filter_node(v.terms[i])

"""
    _q_terms(q::QObject) / _q_terms(q::QorObject) -> Vector{FilterType}

The terms of a `Q` (`filters`) or a `Qor` (`or`): the slot itself, for a writer. A reader takes `_q_nodes`.
"""
_q_terms(q::QObject)::Vector{FilterType} = q.filters
_q_terms(q::QorObject)::Vector{FilterType} = q.or

"""
    _q_nodes(q::QObject) / _q_nodes(q::QorObject) -> QTermView

The terms of a `Q` or a `Qor`, each at its concrete type.
"""
_q_nodes(q::Union{QObject,QorObject})::QTermView = QTermView(_q_terms(q))

"""
    with_collector(f, params, args...) -> f(params, args...)

`f(params, args...)` with the parameter collector at its concrete type (`ParamCollector`), for the
`parameters` slot of an instruction or a query. The caller takes the `nothing` arm first. Any other
value raises a `MethodError` naming `f` and the value (`_unlisted_node`).
"""
function with_collector(f::F, @nospecialize(params), args::Vararg{Any,N}) where {F,N}
  params isa SQLiteParameterizedQuery && return f(params, args...)
  params isa PgParameterizedQuery && return f(params, args...)
  params isa MySQLParameterizedQuery && return f(params, args...)
  return _unlisted_node(f, params, args...)
end

# A value outside a closed set. The slots are typed by their unions, so nothing outside one can be stored
# there; a caller that hands a walk something else (a value read from elsewhere, `nothing` where the
# caller skipped its `nothing` arm) gets a `MethodError` naming `f` and the value, raised without a
# dynamic call. It is the error class a call with no method raised before, not its text: when `f` has an
# untyped method, Julia lists it as a candidate, so read the message as "`f` was not called on this".
@noinline _unlisted_node(f, @nospecialize(node), args::Vararg{Any,N}) where {N} =
  throw(MethodError(f, (node, args...)))

# ── Related rows loaded in one extra query (#2045; `prefetch.jl` holds the code) ──────────────────────

# One relation `prefetch_related` loads, resolved: the rows of `child` that belong to rows of `owner`, read on
# `connect_key`, the key the parents' own query ran on.
# `query`: the caller's own query for the related rows (`"result" => query`), or `nothing` for all of them. `Q` is
# `SQLObjectQuery`, which holds these three types and so is named after them: read them through the aliases below it.
struct PrefetchSourceOf{Q}
  accessor::String
  owner::Models.ModelType
  relation::Union{Models.ReverseRelation,Models.ManyToManyRelation}
  child::Models.ModelType
  connect_key::OptionalString
  query::Union{Nothing,Q}
end

# One parent row's rows of one relation, as its accessor answers with them. `rows` is shared between parents of the
# same key and never handed out: a reader gets copies (`_fresh_rows`). `owner` is the row's data and `key` the value the
# rows were loaded for: they answer only while the row still holds it (`_loaded_key_holds`).
# A write through the accessor sets `valid` to false, and whatever still holds the entry asks the database again.
mutable struct LoadedRelationOf{Q}
  source::PrefetchSourceOf{Q}
  owner::Dict{Symbol,Any}
  key::Some{Any}
  rows::Vector{Dict{Symbol,Any}}
  valid::Bool
end

# What a query carries for `prefetch_related`: the relations to load when it runs (`relations`), or the rows
# already loaded when it is the `all()` of a prefetched row (`loaded`). The loaded rows answer for the query as
# `all()` built it, so the state remembers that query's slots: `_loaded_relation` compares them, and any change
# (a filter, another projection, an order) reads the database. A comparison and not a hook in the fluent methods,
# so a mutator added later cannot forget it, and a query without `prefetch_related` pays one `nothing` test.
struct PrefetchStateOf{Q}
  relations::Vector{String}
  queries::Vector{Union{Nothing,Q}}   # one per relation: its own query, or `nothing`
  loaded::Union{Nothing,LoadedRelationOf{Q}}
  values::Vector{ProjectionNode}
  filter::Vector{FilterNode}
  filters::Int
  order::Vector{SQLTypeOrder}
  # A relation's own query may declare these, so what `all()` built is compared, not that there are none.
  ctes::OrderedCollections.OrderedDict{String,CTEDict}
  custom_join::OrderedCollections.OrderedDict{String,PathJoin}
  alias_join::OrderedCollections.OrderedDict{String,AliasJoin}
end

mutable struct SQLObjectQuery <: SQLObject
  # #1615 / #1599 I4: the concrete model type, the only `PormGModel` there is. An abstract slot made
  # every `q.model.…` read a dynamic dispatch, and `juliac --trim` refused the write path on it (round 3
  # of #1600, W15). Typed as `ModelType` and no deeper: what a model holds is the model graph's (#1604).
  model::Models.ModelType
  connect_key::OptionalString # Override for multi-tenant scenarios
  # #1698: the closed node sets (`ProjectionNode`, `FilterNode` above), read through their walks.
  values::Vector{ProjectionNode}
  filter::Vector{FilterNode} # filters to be used in the query
  insert::OrderedCollections.OrderedDict{String,Any} # values to be used to create or insert (ordered so INSERT/UPDATE column lists follow call order — #97)
  limit::Union{Nothing,Int} # `nothing` = no LIMIT; `0` is LIMIT 0, zero rows (#1049)
  # Add distinct field. Declared here, in the padding after `limit`'s tag, so that `prefetch` below did not make
  # every query object larger (#2045; `test_prefetch_related_2045.jl` holds the size).
  distinct::Bool
  offset::Int               # `0` = no OFFSET, which is what OFFSET 0 means anyway
  order::Vector{SQLTypeOrder}
  group::Vector{String}
  having::Vector{String}
  list_joins::Vector{String} # is ther a better way to do this?
  for_update::Union{Nothing,ForUpdateClause} # #26: row-level lock clause (nothing = no lock)
  # ORDERED for the same reason as `alias_join` below and `insert` above. `build_cte_clause`
  # emits the WITH clause by ITERATING this container, and the CTE bodies' positional parameters
  # are collected in that same pass — so under a plain `Dict` the rendered SQL for one query was
  # decided by how Julia hashed the CTE NAME STRINGS. Renaming a CTE for readability reordered
  # the WITH clause, and so did upgrading Julia: 1.13.0 changed string hashing and flipped the
  # pair in `test_alignment_sqlite.jl`'s "Multiple CTEs" testset, which had been asserting
  # declaration order that a `Dict` never promised. Text and parameters do flip together, so
  # binding stayed correct — what was lost is that the same query rendered the same SQL twice.
  ctes::OrderedCollections.OrderedDict{String,CTEDict}
  # The PATH namespace (#484): `cjoin` / `on()` entries, keyed by a join path on the base model.
  # Ordered because materialization order decides generated alias numbering (#449).
  custom_join::OrderedCollections.OrderedDict{String,PathJoin}
  # The ALIAS namespace (#484): `cjoin_on` entries, keyed by the alias the caller declared.
  #
  # ORDERED, and load-bearing (#449). Binding emits the aliases in dependency order and breaks every
  # tie by iterating this container (`_cjoin_on_emission_order`, #982), so its order decides which of
  # two independent `cjoin_on` joins is emitted first — and with it the generated-alias numbering.
  # Under a plain `Dict` that order came from hashing the ALIAS STRINGS, so renaming an alias for
  # readability changed the statement while reversing the DECLARATION changed nothing. Same reason
  # `insert` above is ordered (#97).
  alias_join::OrderedCollections.OrderedDict{String,AliasJoin}
  parameters::Union{Nothing,ParamCollector}   # #1698: the closed collector set
  # #564 — the canonical kind of each projection, which the build used to write back here beside
  # `parameters`. #1624: the build writes neither any more — both are on its instruction
  # (`instruction.parameters`, `instruction.projection_kinds`), returned by `_render_select` — so on a
  # handler these two slots stay as constructed (`nothing`, an empty map). They are kept because the
  # copy-rule tests assert exactly that (#43), and `Base.deepcopy` still does not carry them.
  projection_kinds::Dict{Symbol,CanonicalType}
  prefetch::Union{Nothing,PrefetchStateOf{SQLObjectQuery}}   # #2045: `nothing` on every query that did not ask for it

  SQLObjectQuery(; model::Models.ModelType, connect_key=nothing, values=ProjectionNode[], filter=FilterNode[], insert=OrderedCollections.OrderedDict{String,Any}(), limit=nothing, offset=0,
    order=SQLTypeOrder[], group=String[], having=String[], list_joins=String[], distinct=false, for_update=nothing, ctes=OrderedCollections.OrderedDict{String,CTEDict}(),
    custom_join=OrderedCollections.OrderedDict{String,PathJoin}(), alias_join=OrderedCollections.OrderedDict{String,AliasJoin}(), parameters=nothing,
    projection_kinds=Dict{Symbol,CanonicalType}(), prefetch=nothing) =
    new(model, connect_key, values, filter, insert, limit, distinct, offset, order, group, having, list_joins, for_update, ctes, custom_join, alias_join, parameters, projection_kinds, prefetch)
end
const PrefetchSource = PrefetchSourceOf{SQLObjectQuery}
const LoadedRelation = LoadedRelationOf{SQLObjectQuery}
const PrefetchState = PrefetchStateOf{SQLObjectQuery}

# `SQLObjectQuery.order` (#1698 phase 2, #1599 slice C): the query's ORDER BY terms. The slot stays
# `Vector{SQLTypeOrder}`: `order_by(x)` stores an `x::SQLTypeOrder` as it is, and `SQLTypeOrder` is exported.
# A caller's own subtype holding `SQLOrder`'s slots renders through them (the readers read `field`,
# `orientation`, `nulls` off it), and one missing a slot raises Julia's `FieldError` where the reader reads it.
# That stays as it was (closing it is decision D-C1 in the slice's PR). `SQLOrder` is the one concrete
# `SQLTypeOrder` PormG defines (`test_trim_shape_pins.jl` checks it), so the readers take two paths:
#   - `with_order_terms(f, q, args...)` calls `f(terms, args...)` with `terms` the closed view
#     (`OrderTermView`, an `AbstractVector{SQLOrder}`) when every term is an `SQLOrder`, which is every query a
#     public spelling builds with PormG's own types. Every call on a term then resolves statically, whatever
#     the callee's method count (#1735): no walk is needed.
#   - Otherwise it hands the slot itself to `f` through `_order_terms_open`, a `@noinline` barrier whose call
#     is dynamic on purpose: `f` runs over `Vector{SQLTypeOrder}` exactly as it did before, specialized at run
#     time on the caller's type, so its SQL, its errors and their order are unchanged. Nothing for that type is
#     compiled into a `juliac --trim` image, where the call is the one verifier row each reader keeps.
#   - `with_order_term(f, t, args...)` is the same split for one term (a window's `order_by` entry).
#   - `_order_terms(q)` is the slot itself, for the writers (`push!`, `map!`, a copy) and `isempty`.
"""
    _order_node(x::SQLTypeOrder) -> SQLOrder

An ordering term at its concrete type. A value outside it (a subtype of `SQLTypeOrder` that PormG does not
define) raises a `MethodError` naming `_order_node` and the value (`_unlisted_node`), the error class a dispatch
with no method raised, as the slot walks refuse an outsider (#1698).
"""
function _order_node(x::SQLTypeOrder)::SQLOrder
  x isa SQLOrder && return x
  return _unlisted_node(_order_node, x)
end

"""
    OrderTermView <: AbstractVector{SQLOrder}

A read-only view of `SQLObjectQuery.order` whose elements are `SQLOrder` (built by `with_order_terms`). It prints
differently from the slot, so never interpolate a view into a message, an error or a log.
"""
struct OrderTermView <: AbstractVector{SQLOrder}
  terms::Vector{SQLTypeOrder}
end
Base.size(v::OrderTermView) = size(v.terms)
Base.IndexStyle(::Type{OrderTermView}) = IndexLinear()
Base.@propagate_inbounds Base.getindex(v::OrderTermView, i::Int)::SQLOrder = _order_node(v.terms[i])

# Whether every ORDER BY term is PormG's own `SQLOrder`, which is when a reader takes the closed view.
_all_sqlorder(terms::Vector{SQLTypeOrder})::Bool = all(t -> t isa SQLOrder, terms)

"""
    with_order_terms(f, q::SQLObjectQuery, args...) -> f(terms, args...)

`f(terms, args...)` over the query's ORDER BY terms: the closed view (`OrderTermView`) when every term is an
`SQLOrder`, the slot itself otherwise, through a dynamic call (`_order_terms_open`), so a caller's own
`SQLTypeOrder` is read as it was. Write `f` for either: it is the formula the reader always ran.
"""
function with_order_terms(f::F, q::SQLObjectQuery, args::Vararg{Any,N}) where {F,N}
  terms = _order_terms(q)
  _all_sqlorder(terms) && return f(OrderTermView(terms), args...)
  return _order_terms_open(f, terms, args...)
end
# The open arm: dynamic by design (see above). `@noinline` and unspecialized in every argument, the reader
# included, so there is one compiled instance per arity (the readers pass 0 to 2 arguments) rather than one per
# reader, each holding the one dynamic call, and nothing for the slot's abstract element is compiled from the
# typed path. One method per arity, not a `Vararg`: an unspecialized splat would be a `Core._apply_iterate`.
@noinline _order_terms_open(@nospecialize(f), @nospecialize(terms)) = f(terms)
@noinline _order_terms_open(@nospecialize(f), @nospecialize(terms), @nospecialize(a)) = f(terms, a)
@noinline _order_terms_open(@nospecialize(f), @nospecialize(terms), @nospecialize(a), @nospecialize(b)) = f(terms, a, b)

"""
    with_order_term(f, t::SQLTypeOrder, args...) -> f(t, args...)

`f(t, args...)` with `t` at `SQLOrder`, or, for a caller's own `SQLTypeOrder`, through the dynamic call
`_order_term_open`, which runs `f` on it as before.
"""
function with_order_term(f::F, t::SQLTypeOrder, args::Vararg{Any,N}) where {F,N}
  t isa SQLOrder && return f(t, args...)
  return _order_term_open(f, t, args...)
end
# The same, for one term.
@noinline _order_term_open(@nospecialize(f), @nospecialize(t)) = f(t)
@noinline _order_term_open(@nospecialize(f), @nospecialize(t), @nospecialize(a)) = f(t, a)
@noinline _order_term_open(@nospecialize(f), @nospecialize(t), @nospecialize(a), @nospecialize(b)) = f(t, a, b)
# An ordering term's field, for `with_order_term`: `getproperty`, as the readers always read it.
_order_term_field(o) = o.field

"""
    _order_terms(q::SQLObjectQuery) -> Vector{SQLTypeOrder}

The ORDER BY terms of a query: the slot itself, for a writer. A reader takes `with_order_terms`.
"""
_order_terms(q::SQLObjectQuery)::Vector{SQLTypeOrder} = q.order

# No `_order_nodes(q)` accessor on purpose: a reader that took the view without `with_order_terms`' check would
# refuse a caller's own `SQLTypeOrder` (`_order_node`'s `MethodError`), which renders today (D-C1).

function Base.deepcopy(obj::SQLObjectHandler)
  return ObjectHandler(object=deepcopy(obj.object))
end

# #43: CTE state must be copied deeply enough that a copy's execution can't mutate
# the original. A shallow `copy(ctes)` aliases the inner CTEDict values, so
# materializing the per-build "model" on one copy clobbered the other. Rebuild each CTEDict
# with a fresh dict: deep-copy the sub-query handler (recursion covers nested CTEs) and carry
# the scalar join config by reference (Pair/String are immutable). Since #1624 a build derives
# nothing into this dict (`CTEState`, on the instruction), so there is no transient key to drop.
function _copy_ctes(ctes::OrderedCollections.OrderedDict{String,CTEDict})::OrderedCollections.OrderedDict{String,CTEDict}
  out = OrderedCollections.OrderedDict{String,CTEDict}()
  for (name, cte_dict) in ctes
    fresh = CTEDict()
    for (k, v) in cte_dict
      # #1599 layer 5: a nested CTE body through the CTE's own typed copy (`_cte_query_copy`), not `deepcopy`'s walk;
      # each value stored at its type, so neither the copy nor the store is a run-time call.
      if v isa ObjectHandler
        fresh[k] = _cte_query_copy(v)::ObjectHandler
      elseif v isa SQLObjectHandler
        fresh[k] = _tree_copy_other(v)::SQLObjectHandler
      elseif v isa String
        fresh[k] = v
      elseif v === nothing
        fresh[k] = nothing
      elseif v isa Pair{String,String}   # `join_field`, the only pair a CTE stores
        fresh[k] = v
      else
        _store_cte_other!(fresh, k, v)
      end
    end
    out[name] = fresh
  end
  return out
end

# Any other value a caller put in the CTE's dict, stored as before, behind one call.
@noinline _store_cte_other!(d::CTEDict, k::String, @nospecialize(v)) = (d[k] = v; nothing)

# #112: a copy must share no MUTABLE state with its original.
#
# Before #484 the entries were `Dict{String,Any}` and `on()` rewrote them in place, so a shallow
# `copy` let a copy's `on()` rewrite the original's join definition. #484 made the entries immutable
# structs and every writer replace-on-update, which closes that route — but an immutable struct is
# only as immutable as what it points at, and `filters` is a `Vector`. Measured on this branch before
# the vector copy went in: `push!(q2.object.custom_join["owner"].filters, …)` after `q2 = q.copy()`
# added a predicate to the ORIGINAL's rendered ON clause. Grepped at the time of writing, no `src/`
# reader of a stored filters vector mutates it — but that is a snapshot, not an invariant, and
# keeping the guarantee a PROPERTY of the copy rather than a convention every future writer has to
# remember is the whole point of #112. `test_order_by_joins.jl` already reaches for that idiom
# white-box.
#
# What stays shared, deliberately: the vector's `FilterType` ELEMENTS (every writer replaces the
# whole vector; none edits an element), and `PathJoin.field` / `AliasJoin.target`, which hold a
# ModelType → Module that `deepcopy` cannot traverse — the very reason the original copy was shallow.
#
# Both containers are ORDERED (#449) and rebuilt by insertion, so declaration order survives a
# `.copy()`; an unordered accumulator here would silently re-hash it out on every copy.
function _copy_path_joins(m::OrderedCollections.OrderedDict{String,PathJoin})::OrderedCollections.OrderedDict{String,PathJoin}
  out = OrderedCollections.OrderedDict{String,PathJoin}()
  for (path, config) in m
    out[path] = PathJoin(copy(config.filters), config.field, config.join_type, config.link_type)
  end
  return out
end
function _copy_alias_joins(m::OrderedCollections.OrderedDict{String,AliasJoin})::OrderedCollections.OrderedDict{String,AliasJoin}
  out = OrderedCollections.OrderedDict{String,AliasJoin}()
  for (alias, config) in m
    out[alias] = AliasJoin(config.target, copy(config.filters), config.join_type)
  end
  return out
end

# #1599 layer 7, #1694: the insert map of a copied query. Every handler a read or a bulk writer copies has an empty one
# (only `create`/`update`/`get_or_create`/`update_or_create` fill it, on their own object), and `deepcopy` walked an
# `OrderedDict`'s fields generically, each field a call a trimmed image has no code for: the trimmed `bulk_update`
# stopped at `deepcopy_internal(::Vector{Int32}, …)`, the map's `slots`. An empty map is a fresh empty map, which
# iterates, compares and grows as the copy did.
#
# #1684: a filled map (a handler `create` or `update` wrote through, then copied) is rebuilt pair by pair in its order,
# each value copied at its type (`_copy_insert_value`), where `deepcopy` walked it generically. The rebuilt map has
# the same pairs in the same order, so it iterates, compares and grows as `deepcopy`'s did; only its internal slots are
# compacted, which nothing reads.
function _copy_insert(d::OrderedCollections.OrderedDict{String,Any})::OrderedCollections.OrderedDict{String,Any}
  out = OrderedCollections.OrderedDict{String,Any}()
  for (k, v) in d
    _put_insert!(out, k, _copy_insert_value(v))
  end
  return out
end
# One value of the map, as `deepcopy` copied it, at its type: a value nothing can change (a string, a bits value: the
# integers, floats, `Bool`, dates, times, periods, a UUID; `nothing`, `missing`; the immutable decimal and zoned
# timestamp) shared, a vector of such values copied, an expression (`update("laps" => F("laps") + 1)`) through the
# tree copy (`_tree_copy_value`), anything else deep-copied behind one `@noinline` call, the designed open arm. Its own
# walk: the tree copy's arms are not widened (#1843's precompile hazard).
function _copy_insert_value(@nospecialize(v))
  (v === nothing || v === missing) && return v
  v isa String && return v
  isbits(v) && return v
  v isa Union{Decimals.Decimal,TimeZones.ZonedDateTime} && return v
  v isa Vector{Int64} && return copy(v)
  v isa Vector{String} && return copy(v)
  v isa Vector{Float64} && return copy(v)
  v isa Union{FExpression,FObject,WindowFunction,SQLField,SQLText} && return _tree_copy_value(v)
  return _copy_insert_other(v)
end
@noinline _copy_insert_other(@nospecialize(v)) = deepcopy(v)

# #1698: the query's own slot, element by element through its walk. `_query_copy` copies the slot at its types
# (`_filter_slot_copy`, #1684); this method stays for a caller that deep-copies the vector itself.
Base.deepcopy(filter::Vector{FilterNode}) = FilterNode[with_filter_node(deepcopy, f) for f in filter]
Base.deepcopy(obj::SQLObjectQuery) = _query_copy(obj, nothing)

# A copy of `obj` with `values` as its projection, every other slot copied at its type (#1599 layer 5, #1684):
# `deepcopy` and `.copy()` pass `nothing`, a typed deep copy of the projection (`_tree_copy_values`), a CTE's stored
# query a one-level one (`_cte_query_copy`). `order`, when given, is the copy's ORDER BY terms, already copied
# (`_tree_copy_handler`); `nothing` copies them here (`_tree_copy_order`). Each slot holds what `deepcopy`'s copy held.
function _query_copy(obj::SQLObjectQuery, projection::Union{Nothing,Vector{ProjectionNode}},
                     order::Union{Nothing,Vector{SQLTypeOrder}} = nothing)
  try
    return SQLObjectQuery(
      model=obj.model,  # PormGModel doesn't need deep copy (immutable reference)
      connect_key=obj.connect_key,
      values=projection === nothing ? _tree_copy_values(obj) : projection,
      filter=_filter_slot_copy(obj.filter),   # #1684: at each node's type
      insert=_copy_insert(obj.insert),   # #1599 layer 7, #1684: without the generic walk
      limit=obj.limit,
      offset=obj.offset,
      order=order === nothing ? _tree_copy_order(obj) : order,   # the slot (#1599 slice C)
      group=copy(obj.group),   # `Vector{String}`: a fresh vector of the same immutable strings, as `deepcopy`'s
      having=copy(obj.having),
      list_joins=copy(obj.list_joins),
      distinct=obj.distinct,
      for_update=obj.for_update,  # #26: immutable/set-once lock clause — share by reference (like distinct)
      ctes=_copy_ctes(obj.ctes),  # #43: independent CTE state (a deep copy of each sub-query)
      custom_join=_copy_path_joins(obj.custom_join),  # #112/#484: fresh map, fresh filters vectors
      alias_join=_copy_alias_joins(obj.alias_join),    # (`field` / `target` shared by ref — see above)
      prefetch=_copy_prefetch(obj.prefetch)   # #2045: the relations to load; never the rows already loaded
    )
  catch e
    @pormg_debug false
    @error "Error in deepcopy for SQLObjectQuery" exception = (e, catch_backtrace())
    rethrow(e)
  end
end

#
# SQLInstruction Objects (instructions to build a query)
#
@kwdef mutable struct InstructionObject <: SQLInstruction
  text::String # text to be used in the query
  table_alias::SQLTableAlias
  alias::String
  # #1698: the query this instruction builds, always an `SQLObjectQuery`. It was the abstract `SQLObject`
  # only because that struct was defined after this one, so every `instruc.object.…` read dispatched at
  # run time in front of the closed slots behind it.
  object::SQLObjectQuery
  select::Vector{SQLField} = SQLField[] # one slot per projection; `get_select_query` sizes it (#1335). #1698: `SQLField`, the only `SQLTypeField`
  # #1593: the clause vectors are typed at construction (`String[]`, not an `Any[]` converted on
  # assignment) and stay eager — every build reads them, from the render and the dialects.
  join::Vector{String} = String[]  # values to be used in join query
  _where::Vector{String} = String[]  # values to be used in where query
  aggregate::Bool = false
  group::Vector{String} = String[]  # values to be used in group query
  # #789: every non-aggregate `PARTITION BY` / `ORDER BY` term a window's OVER clause rendered, with
  # the values it bound, in render order. `_group_window_terms!` adds them to `group` once the
  # statement is known to aggregate; rendering them a second time there would bind them twice.
  # `nothing` until the first window (#1593); write through `_window_group_terms!`.
  window_group_terms::Union{Nothing,Vector{Tuple{String,Vector{Any}}}} = nothing
  # #1115: the `order_by` terms `get_order_query` rendered but left out of `group` because they hold
  # an aggregate or a window, as declared. `_check_mixed_grouping` walks exactly these — a term that
  # resolved to a projection alias is not here: its expression is the projection's, already checked
  # there, even where a NULL sort key repeats it (#1130). `nothing` until the first such term (#1593).
  ungrouped_order_terms::Union{Nothing,Vector{SQLField}} = nothing
  # #1130: the values each projection bound, by output name, in the order its markers print. An ORDER
  # BY term that repeats a projection's SQL in its NULL sort key (`_projection_null_key`) binds them
  # again from here, so the projection is never rendered a second time. `nothing` until a projection
  # binds a value (#1593).
  projection_params::Union{Nothing,Dict{String,Vector{Any}}} = nothing
  # #1130: the ORDER BY terms whose NULL sort key kept the projection's alias, which no FROM column
  # named when ORDER BY rendered; `_refuse_late_shadowed_null_key` rechecks them once every join exists.
  # `nothing` until the first one (#1593).
  alias_null_keys::Union{Nothing,Vector{String}} = nothing
  # #1130: this build is the predicate of an UPDATE or DELETE (`build(…; mutation = true)`).
  mutation::Bool = false
  # #1431: the caller checks the RIGHT/FULL capability rows itself, against the statement it prints
  # (`update()`), so `build_row_join_sql_text` leaves them to it (`build(…; defer_outer_join_check = true)`).
  defer_outer_join_check::Bool = false
  having::Vector{String} = String[] # values to be used in having query
  order::Vector{String} = String[] # values to be used in order query
  # df_join::Union{Missing, DataFrames.DataFrame} = missing # dataframe to be used in join query
  row_join::Vector{JoinRow} = JoinRow[] # the materialized joins, one typed row each (#487)
  # The path of each join `_insert_join` tracked (model__model__ etc). `nothing` until the first (#1593).
  row_path::Union{Nothing,Vector{String}} = nothing
  # #169: the alias each relation path's join ended up under, keyed by the CANONICAL path — what a
  # `select_for_update(of = …)` target resolves through. `row_path` cannot answer that: it is not
  # aligned with `row_join` and records nothing on a dedup hit. Written by `_finish_hop!` and the M2M
  # branch only when this query takes a row lock (`_records_lock_targets`) — an `of` lock resolves
  # through it, a lock without `of` names the outer join it refuses by it (#1106) — so the other
  # builds never allocate it (#41).
  join_alias_by_path::Union{Nothing,Dict{String,String}} = nothing
  # #977: each `on()` / `cjoin(filters = …)` path's conditions, BOUND — every left-side column lowered
  # onto the path, every check run — by `_bind_join_conditions!` before anything renders, and its
  # explicit `join_type`. Both keyed by the CANONICAL path (`_canonical_join_path`: the FK short form
  # resolved), so `on("status", …)` and a traversal spelled `status_id__…` find each other. The query
  # object keeps them as written; a hop reads them from here (`_finish_hop!`).
  # Both `nothing` until the query declares an `on()` / `cjoin(filters = …)` path (#1593).
  join_conditions::Union{Nothing,Dict{String,Vector{FilterType}}} = nothing
  join_type_overrides::Union{Nothing,Dict{String,String}} = nothing
  # #982: the `cjoin_on` half of the same binding (`_bind_cjoin_on_conditions!`). `cjoin_on_paths` is
  # every relation path an alias's ON clause names, as the segments `build()` materializes BEFORE the
  # alias rows, so rendering that ON clause adds no join; `cjoin_on_order` is the order the alias rows
  # are emitted in — every alias after the aliases its ON clause names, declaration order otherwise.
  # The three are `nothing` until the query declares a `cjoin_on` alias (#1593).
  cjoin_on_paths::Union{Nothing,Vector{Vector{String}}} = nothing
  # #1002: for each `cjoin_on_paths` entry, the alias whose ON clause names it and the column as the
  # caller wrote it — what a cardinality refusal quotes.
  cjoin_on_written::Union{Nothing,Vector{Tuple{String,String}}} = nothing
  cjoin_on_order::Union{Nothing,Vector{String}} = nothing
  # #1002: every hop of this build that can repeat or drop a base row — a reverse or ManyToMany hop, or
  # a forward one to a non-unique column — keyed by the alias of the row that survived dedup, with what
  # first reached it and whether a declaring introducer reached it too (`_record_join_reach!`).
  # `_check_join_cardinality` reads it. `nothing` until the first such hop: most builds have none, and a
  # build is allocation-sensitive (#41).
  join_reaches::Union{Nothing,Dict{String,JoinReach}} = nothing
  # #1367: the aliases whose join type `on(path, join_type = …)` STATED (`join_type_overrides`), under the
  # dedup survivor's alias (`_finish_hop!`). `_promote_outer_joins!` derives a join type and never
  # replaces a stated one. `nothing` until the first such hop, for #41's reason.
  stated_join_types::Union{Nothing,Set{String}} = nothing
  # #2067: every relation hop of a query that has an `on()` / `cjoin` path, and whether two of them share a join. In any other
  # query only a hop that asks for INNER where an earlier path joined LEFT (`_record_hop!`), so most leave them `nothing` and
  # `false`.
  join_hops::Union{Nothing,Vector{JoinHop}} = nothing
  joins_shared::Bool = false
  # #2067: in such a query, the canonical paths a WHERE leaf that must see a parent with no row there crosses (`RenderScope.outer`,
  # #1367), whichever of the paths of a shared join it names.
  outer_paths::Union{Nothing,Vector{String}} = nothing
  # #174: each alias's ON conditions as `build_row_join_sql_text` rendered them — markers bound once,
  # into `:join`. The correlated UPDATE … FROM carries them into its WHERE from here; rendering them a
  # second time would bind every value twice. `nothing` until the first such ON clause (#1593).
  cjoin_on_rendered::Union{Nothing,Dict{String,Vector{String}}} = nothing
  # array_join::Array{String, 2} = Array{String, 2}(undef, 30, 8) # array to be used in join query (meaby the best way to do this)
  # The three memos (#474) are `nothing` until their first write (#1593), through `memos.jl` only.
  tab_field_cache::Union{Nothing,Dict{MemoKey,Models.AnyField}} = nothing # cache to be used in join query (#474: keyed by MemoKey; #1599 round 7, row 30: #1604's closed field set, so a read is never the abstract `PormGField`)
  # #27: the membership set of resolved JSON-lookup paths (e.g. "payload__driver"). Added when the
  # JSON-path gate renders an extraction; tested by the filter-render branch to bind the RHS as
  # plain text (not through the JSON formatter) and to reject containment operators on a nested key
  # path.
  #
  # #478 — this was a `Dict` mapping to `(JSON base field, validated key segments)`, and both halves
  # of that value were dead. The base field is separately written to `tab_field_cache` on the very
  # next line of `_render_json_lookup`, the segments are consumed by `Dialect._json_extract_expr`
  # BEFORE the write, and both readers were `haskey` membership tests — `_render_json_lookup_comparison`
  # re-derives everything it needs from the filter expression it is handed. It was a `Set` wearing a
  # `Dict`'s allocation, so it is spelled as one now. Reach it through `memo_json_lookup` (`memos.jl`).
  json_lookup_paths::Union{Nothing,Set{MemoKey}} = nothing
  # #2042: what each relation path (its segments joined by `_relation_name`) resolved to, through `memo_relation` (`memos.jl`) only.
  relation_joins::Union{Nothing,Dict{MemoKey,RelationJoin}} = nothing
  # #564 — the canonical kind each PROJECTION evaluates to, keyed by the RESULT-ROW column name
  # (`_projection_output_name`, the same expression `_query_select` renders the `AS` alias from, so
  # this key and the one the driver hands back agree by construction rather than by coincidence).
  #
  # DELIBERATELY NOT A FOURTH MEMO, and not reached through `memos.jl`. The three memos there are
  # RESOLUTION caches keyed by `MemoKey` — a namespace plus a name — consulted DURING the build to
  # avoid re-resolving an expression. This is a description of the RESULT SET, consumed AFTER the
  # build by a reader whose only handle on a column is the name the driver gave it: `_list_raw` has
  # no namespace to key with, and routing this through `memo_key` would force it to invent one.
  projection_kinds::Dict{Symbol,CanonicalType} = Dict{Symbol,CanonicalType}()
  # #888 — the read kind of each `Subquery(...)` this build RENDERED, keyed by the node itself. The
  # inner build records its one projection's kind (`projection_kinds` above, written back onto the
  # rendered copy of the handler); `_get_select_query(::SubqueryObject)` files it here, and
  # `_read_kind` (and `_subquery_read_record`) read it AFTER the render — the order every other kind
  # lookup keeps (#564). Not a memo, for the reason `projection_kinds` gives: it describes a result,
  # it has no `MemoKey` namespace, and nothing reads it to skip a render. Keyed by IDENTITY because
  # the kind is a function of the node's own query, so a node projected twice answers the same, and
  # the caller's node is never written to (#508). `nothing` until the first typed subquery: most
  # builds render none, and a build is allocation-sensitive (#41).
  subquery_kinds::Union{Nothing,IdDict{SubqueryObject,CanonicalType}} = nothing
  # #929 — and the FORMATTER a value compared with that subquery must satisfy: its one projected
  # column's, as the inner build resolved it (`_expression_formatter` over the inner instruction, so a
  # joined path and `Max(…)` over a column answer too). Kept beside the kind, not derived from it:
  # `field_canonical_kind` names only the kinds the read path owns, so a uuid column has a formatter
  # but no kind. Same keying and laziness as `subquery_kinds`.
  subquery_formatters::Union{Nothing,IdDict{SubqueryObject,Function}} = nothing
  # #1124 — and the textless CLASSIFICATION of that column (`_concat_textless_operand` over the inner
  # instruction, in the same `built` window as the formatter). Kept beside the two above because
  # neither can stand in for it: a float has no read kind, and the number formatter is the
  # integer's too, so `Concat(…, Subquery(<float>))` built while the float itself was refused. The
  # `(kind, what)` pair the classifier answers for the inner expression, read by its `SubqueryObject`
  # arm. Same keying and laziness as `subquery_kinds`.
  subquery_textless::Union{Nothing,IdDict{SubqueryObject,Tuple{Symbol,String}}} = nothing
  # #1111 — and what the same expression answers once DIVIDED (`_whole_numeric_operand`: a whole
  # number PostgreSQL types `numeric`), recorded in the same window, so `Subquery(…) / 2` is refused
  # where `Floor(x) / 2` is. Separate from the textless record because the expression alone has one
  # text; only the division splits it.
  subquery_whole_numeric::Union{Nothing,IdDict{SubqueryObject,Tuple{Symbol,String}}} = nothing
  # #1482 — and whether the expression carries an uncast JSON key's value (`_json_number_side`), so
  # arithmetic over `Coalesce(Subquery(…), 0)` is refused as over the key (#1483). Same keying.
  subquery_json_key::Union{Nothing,IdDict{SubqueryObject,Tuple{String,String}}} = nothing
  # #1153 — and its kind under EVERY policy (`_expression_kind` over the inner instruction, in the
  # same window): `subquery_kinds` is the READ kind, which names no integer or float, so
  # `Floor(Subquery(<integer>))` was `numeric` on PostgreSQL. Same keying and laziness as above.
  subquery_all_kinds::Union{Nothing,IdDict{SubqueryObject,CanonicalType}} = nothing
  # #1110 — the subqueries whose read kind (`subquery_kinds`) is a declared decimal the engine left
  # unapplied (`_reads_unapplied_declaration`): the projection applies its width on read, a value
  # composed over it is the computed number it means. Same keying and laziness as above.
  subquery_unapplied::Union{Nothing,IdDict{SubqueryObject,Bool}} = nothing
  # #1624 — the state each CTE body's build derived (`CTEState`), by CTE name, handed in by the caller
  # that rendered the WITH clause (`build_cte_clause` runs before this instruction exists). `nothing`
  # when this statement renders no WITH: `update()`/`bulk_update` pass none, which is what the #433
  # refusal reads ("the statement being built emits no WITH clause").
  cte_state::Union{Nothing,Dict{String,CTEState}} = nothing
  connection::ConnType = nothing
  # array_defs::SQLTypeArrays = SQLArrays()
  cache::Union{Nothing,Dict{MemoKey,SQLField}} = nothing   # #1698: `select`'s memo, the same node set
  django::OptionalString = nothing
  parameters::Union{Nothing,ParamCollector} = nothing # parameters to be used in the query (#1698: the closed collector set)
  outer::Union{Nothing,SQLInstruction} = nothing # parent query instruction for correlated subqueries
  # #1557: the name of the CTE whose BODY this instruction builds, or "" when it builds no CTE body.
  # `build_cte_clause` builds each body as a query of its own, with `outer = nothing` even when the
  # CTE belongs to a correlated subquery, so an `OuterRef` there has nothing to resolve against. The
  # one refusal point (`_get_filter_query(::OuterRefObject)`) reads this to say so, instead of telling
  # a user already inside an `Exists` to build a correlated subquery.
  cte_body::String = ""
  # #1557: whether the query that DECLARES that CTE is itself correlated (has an enclosing query), so
  # the refusal only sends the user there when an `OuterRef` would resolve in it.
  cte_body_correlated::Bool = false
  # #74 fan-out guard: record each at-risk aggregate's source alias so build() can refuse
  # silently-inflated COUNT/SUM/AVG. To-many joins carry `ModelJoin.to_many` (stamped onto the dedup
  # survivor by `_flag_to_many!`) or `AnchorlessJoin.to_many` (#174, `_cjoin_on_to_many`) and the many-side alias set is derived from the *deduped* row_join at check time
  # (deriving avoids over-counting when _cache_join builds the same join twice). See _check_aggregate_fanout.
  # `nothing` until the first aggregate (#1593).
  agg_sources::Union{Nothing,Vector{AggSource}} = nothing
  # #194 grouped-correlation guard — same evidence-plumbing shape as `agg_sources` above, and for
  # the same reason: what the guard needs cannot be read back off the rendered state.
  #
  # The render state the #194 recorder reads — see `RenderScope`. Written ONLY through `with_scope`,
  # which restores the previous scope in a `finally`; `test/unit/test_render_scope.jl` scans for any
  # other write.
  scope::RenderScope = RenderScope()
  # One entry per OuterRef actually RENDERED inside a correlated subquery of this query, whatever
  # clause it sits in — the guard, not the recorder, decides which ones matter (#932).
  # Written at resolution time rather than collected by walking the inner query's AST, because the
  # two have opposite failure modes: a walker must enumerate every node type an OuterRef can hide in
  # and every miss is a silent wrong number, while a recorder's invariant — "a ref that was not
  # recorded was not rendered, and a ref that was not rendered cannot affect the answer" — holds by
  # construction. A walk is also actively WRONG here: `_build_exists_query` discards the inner
  # `values()`, so `Exists(q.values("t" => Lower(OuterRef("surname"))))` never renders that ref, and
  # a collector reading `.values` would refuse a correct query.
  #
  # `expr` is the resolved outer SQL (`"Tb"."driverid"`), directly comparable to the group set —
  # which is why the guard needs no parallel semantic bookkeeping on the group side. `phase` and
  # `group_key` are the scope at the moment of rendering — the two facts a walker could not know.
  # `nothing` until the first correlated reference (#1593).
  outer_refs::Union{Nothing,Vector{CorrelatedRef}} = nothing
end

# #1593: the containers above that only a join condition, a `cjoin_on`, a window, an aggregate, a
# correlated subquery or a JSON lookup fills are `nothing` until their first write, as the six lazy
# fields before them (`join_reaches`, …): a plain read fills none of them, and a build is
# allocation-sensitive (#41). Each is written through its accessor below, which allocates it on first
# use; a reader takes the `nothing` arm (`_lazy_isempty`, `_lazy_length`, `_lazy_get`,
# `something(x, ())`). The three memos have theirs in `memos.jl`, their only reader (#474).
_window_group_terms!(i::InstructionObject)::Vector{Tuple{String,Vector{Any}}} =
  (v = i.window_group_terms; v === nothing ? (i.window_group_terms = Tuple{String,Vector{Any}}[]) : v)
_ungrouped_order_terms!(i::InstructionObject)::Vector{SQLField} =
  (v = i.ungrouped_order_terms; v === nothing ? (i.ungrouped_order_terms = SQLField[]) : v)
_projection_params!(i::InstructionObject)::Dict{String,Vector{Any}} =
  (v = i.projection_params; v === nothing ? (i.projection_params = Dict{String,Vector{Any}}()) : v)
_alias_null_keys!(i::InstructionObject)::Vector{String} =
  (v = i.alias_null_keys; v === nothing ? (i.alias_null_keys = String[]) : v)
_row_path!(i::InstructionObject)::Vector{String} =
  (v = i.row_path; v === nothing ? (i.row_path = String[]) : v)
_join_conditions!(i::InstructionObject)::Dict{String,Vector{FilterType}} =
  (v = i.join_conditions; v === nothing ? (i.join_conditions = Dict{String,Vector{FilterType}}()) : v)
_join_type_overrides!(i::InstructionObject)::Dict{String,String} =
  (v = i.join_type_overrides; v === nothing ? (i.join_type_overrides = Dict{String,String}()) : v)
_stated_join_types!(i::InstructionObject)::Set{String} =
  (v = i.stated_join_types; v === nothing ? (i.stated_join_types = Set{String}()) : v)
_cjoin_on_paths!(i::InstructionObject)::Vector{Vector{String}} =
  (v = i.cjoin_on_paths; v === nothing ? (i.cjoin_on_paths = Vector{String}[]) : v)
_cjoin_on_written!(i::InstructionObject)::Vector{Tuple{String,String}} =
  (v = i.cjoin_on_written; v === nothing ? (i.cjoin_on_written = Tuple{String,String}[]) : v)
_cjoin_on_order!(i::InstructionObject)::Vector{String} =
  (v = i.cjoin_on_order; v === nothing ? (i.cjoin_on_order = String[]) : v)
_cjoin_on_rendered!(i::InstructionObject)::Dict{String,Vector{String}} =
  (v = i.cjoin_on_rendered; v === nothing ? (i.cjoin_on_rendered = Dict{String,Vector{String}}()) : v)
_agg_sources!(i::InstructionObject)::Vector{AggSource} =
  (v = i.agg_sources; v === nothing ? (i.agg_sources = AggSource[]) : v)
_outer_refs!(i::InstructionObject)::Vector{CorrelatedRef} =
  (v = i.outer_refs; v === nothing ? (i.outer_refs = CorrelatedRef[]) : v)

# Read a lazy container as empty while it is unset.
_lazy_isempty(x)::Bool = x === nothing || isempty(x)
_lazy_length(x)::Int = x === nothing ? 0 : length(x)
_lazy_get(d, key, default) = d === nothing ? default : get(d, key, default)

# #444 — a CTE column reference. `SQLTypeCTE` (Kernel.jl) was declared with zero subtypes and zero
# uses; this is what it was reserved for. Deliberately NOT `<: SQLTypeF`: that would auto-admit the
# type into `FilterType`, `FObject.column` and the ~18 `functions.jl` unions for free, which is
# exactly the hazard — `Sum(CTE(...))` would silently construct (it is refused, see functions.jl)
# and a bare `filter(CTE("ev","sku"))` with no pair would parse as a standalone filter. Every
# admission below is a named seam, on purpose.
@kwdef struct CTEReference <: SQLTypeCTE
  name::String        # the `.with(...)` label this column belongs to
  path::String        # a field path INSIDE that CTE
  desc::Bool = false  # order_by only; refused everywhere else
end

"""
    CTE(name::AbstractString, path::AbstractString; desc::Bool = false) -> CTEReference

Reference a column of a CTE declared with [`.with(...)`](@ref object) as an **object** rather than
as the ordinary `"<name>__<path>"` string. Both spellings mean the same column and render identical
SQL; the object is the **disambiguator** (#444, #492).

A CTE name that collides with nothing needs no object — `values("ev__sku")` is the idiomatic
spelling. Write the handle when the CTE's name *also* names something on the model, because then the
shared `__` path has two readings and PormG refuses to choose:

```julia
driver_totals = M.Result.objects
driver_totals.values("driverid", "n" => Count("resultid"))

q = M.Result.objects
q.with("driverid" => driver_totals)       # "driverid" is ALSO a ForeignKey of Result
q.values("points", "driverid__surname")   # → AmbiguousFieldError: the FK, or the CTE?
q.values("points", "n" => CTE("driverid", "n"))   # the CTE's column, explicitly
```

It is also required on the **right** of a filter pair, where a bare string is a value rather than a
column: `filter("surname" => CTE("d91", "surname"))` correlates, while
`filter("surname" => "d91__surname")` compares `surname` against that literal text — quietly
matching nothing on a text column, and raising `FilterError` on a numeric one.

A handle sits on either side of a comparison operator (`==`, `!=`, `<`, `<=`, `>`, `>=`), as `F(...)`
does: `filter(CTE("driverid", "n") > 5)` and `filter(F("points") == CTE("d91", "points"))` (#1529).
It takes `+ - * /` on either side as `F(...)` does too — `CTE("best", "best") - F("points")`,
`2 * CTE("driverid", "n")`, `CTE("s", "first") + Day(7)` — and a date, timestamp or duration column
is typed as one, so its arithmetic is date arithmetic on every engine (#1539).

The second argument is a **path**, not a bare column, and carries the same `__` vocabulary the rest
of PormG uses — a hop out of the CTE through a projected ForeignKey, a JSON sub-path, or an operator
suffix:

```julia
q.filter(CTE("ev", "sku") => "ABC")                       # plain column
q.values("s" => CTE("ev", "parent__sku"))                 # hop through a projected FK
q.filter(CTE("ev", "meta__driver") => "senna")            # JSON sub-path
q.filter(CTE("ev", "seen__@yyyy_mm__@lte") => "1991-10")  # operator suffix
q.order_by(CTE("monaco_stats", "total_points"; desc = true))
```

An unaliased projection is named by joining the two with a double underscore —
`values(CTE("parent", "sku"))` emits the output column `parent__sku`, byte-identical to what
`values("parent__sku")` produces.

SQL functions, aggregates and window clauses accept a handle wherever they accept a field path —
`Lower(CTE("ev","sku"))`, `Cast(CTE("ev","qty"), "text")`, `Sum(CTE("ev","qty"))`,
`Rank(over = WindowOver(partition_by = CTE("ev","sku")))`.

`desc = true` is meaningful in `order_by(...)` and in a window's `order_by`; anywhere else it raises
a `QueryBuildError`. Both take the string's `-` prefix too, so it is a convenience rather than the
only way to order descending. A CTE column cannot be referenced from `on(...)`, `cjoin(...)` or
`cjoin_on(...)` — those clauses target model relations — however it is spelled, including as the
operand of an `F` comparison.

See also [Subqueries and CTEs](read/subqueries_and_ctes.md).
"""
function CTE(name::AbstractString, path::AbstractString; desc::Bool=false)
  normalized_name = String(name)
  normalized_path = String(path)
  isempty(normalized_name) && throw(QueryBuildError("CTE requires a non-empty CTE name"))
  # Refused HERE rather than at build time, where the same mistake surfaced as
  # "CTE reference 'ev' must include a field name" after a join had already been planned.
  isempty(normalized_path) && throw(QueryBuildError(
    "CTE(\e[4m\e[31m$(normalized_name)\e[0m, \"\") requires a column path inside the CTE. " *
    "Example: \e[4m\e[32mCTE(\"$(normalized_name)\", \"sku\")\e[0m."))
  # The CTE NAME is not identifier-validated here on purpose: `_with` already validates it
  # fail-closed at declaration (#394), and duplicating the check would fire with a less specific
  # message on the call that is not the one at fault.
  return CTEReference(name=normalized_name, path=normalized_path, desc=desc)
end

# #1529 — `Base.:(==)` on this type builds a PREDICATE (the comparison methods in `operators.jl`), so
# the generic `isequal` fallback, which calls `==` and expects a `Bool`, would throw a `TypeError` in a
# `Dict`, a `Set` or `unique`. The struct is immutable and compared by value in `hash`, so identity is
# the answer, as `JoinedReference` has had since #481 (see its block below for the `::Missing` arm).
Base.isequal(a::CTEReference, b::CTEReference) = a === b
Base.isequal(::CTEReference, ::Any) = false
Base.isequal(::CTEReference, ::Missing) = false

# The output/cache spelling of a CTE reference — `name__path`. It is byte-identical to what the
# pre-#444 string form produced, which is what lets every `_as`-keyed consumer downstream
# (`instruct.cache`, `tab_field_cache`, ORDER BY alias matching, the #352/#373 sargable rewrite,
# the #441 duplicate-projection guard, and result-column names) keep working unchanged.
_cte_as(name::AbstractString, path::AbstractString) = string(name, "__", path)
_cte_as(ref::CTEReference) = _cte_as(ref.name, ref.path)

# Guard for every site that accepts a CTE reference but cannot express an ordering direction.
function _reject_cte_desc(ref::CTEReference, context::AbstractString)
  ref.desc && throw(QueryBuildError(
    "\e[4m\e[31mdesc = true\e[0m on \e[4m\e[31mCTE(\"$(ref.name)\", \"$(ref.path)\")\e[0m is only " *
    "meaningful in \e[4m\e[32morder_by(...)\e[0m, not in $(context). Drop it here."))
  return ref
end

# #481 — a column of a `cjoin_on` joined copy. Same shape and the same reasoning as `CTEReference`
# one level up: NOT `<: SQLTypeF`, so it is not auto-admitted into `FilterType`, `FObject.column`
# and the ~18 `functions.jl` unions; every admission is a named seam. It is also NOT `<: SQLTypeCTE`,
# because the two are opposites at the one place it matters — a CTE handle is REFUSED inside a join
# ON clause (`_guard_no_cte_reference`), which is exactly where a joined-copy reference belongs.
#
# Immutable: nothing rewrites a reference in place, and the retag walker replaces rather than
# mutates. That also makes it safe to share between a `deepcopy`'d field and its original.
struct JoinedReference <: SQLTypeJoined
  alias::String       # the `cjoin_on(...; alias = ...)` label this column belongs to
  path::String        # a column ON THAT MODEL (optionally with an operator suffix)
  desc::Bool          # order_by only; refused everywhere else
end

"""
    Joined(alias::AbstractString, path::AbstractString; desc::Bool = false) -> JoinedReference

Reference a column of the joined copy declared by [`.cjoin_on(...)`](@ref object). The joined copy's
columns live in their **own namespace**, so an alias may share a name with a model field or with a
CTE and neither shadows the other (#481):

```julia
q = M.Result.objects
q.cjoin_on(M.Driver, alias = "d", on = [Joined("d", "driverid") == F("driverid")])
q.values("points", "who" => Joined("d", "surname"))
q.filter(Joined("d", "nationality") => "Brazilian")
```

Inside a `cjoin_on` `on` list the two sides of the join are named by how you write the reference:

| You write | Resolves to |
|-----------|-------------|
| `F("col")` (bare) | the **base** table — the query's own model |
| `Joined("d", "col")` | the **joined copy** declared under `alias = "d"` |

A reference may name **another** `cjoin_on`'s alias, which is how a join correlates against a third
table, in either declaration order: the alias it names is emitted first (#982). Operator
suffixes work in `filter(...)`, so a comparison against a literal on the joined side is an ordinary
pair — `filter(Joined("d", "points__@gte") => 3)`.

`desc = true` is meaningful in `order_by(...)` and in a window's `order_by`; anywhere else it raises
a `QueryBuildError`. An unaliased projection is named by joining the two with a double underscore,
so `values(Joined("d", "surname"))` emits the output column `d__surname`.

This replaces the `F("d.surname")` dotted-string spelling, which was removed in the same change: it
resolved fail-open (a typo in the alias reported an unknown *field* named `"typo.col"`), it could not
carry an operator suffix, and the bare string form could not be projected — `values("d.surname")`
raised, because the dotted branch lived on the filter resolver only. (Wrapped in `F(...)` it did
project, since `F` routes through that resolver.)

See also [Custom Joins](read/custom_joins.md).
"""
function Joined(alias::AbstractString, path::AbstractString; desc::Bool=false)
  normalized_alias = String(alias)
  normalized_path = String(path)
  isempty(normalized_alias) && throw(QueryBuildError("Joined requires a non-empty cjoin_on alias"))
  isempty(normalized_path) && throw(QueryBuildError(
    "Joined(\e[4m\e[31m$(normalized_alias)\e[0m, \"\") requires a column on the joined model. " *
    "Example: \e[4m\e[32mJoined(\"$(normalized_alias)\", \"surname\")\e[0m."))
  # The alias is not identifier-validated here on purpose: `_cjoin_on` already validates it
  # fail-closed at declaration, and an alias that could not pass that check can never match a
  # declared one — so it reports as an unknown alias, naming the ones that exist.
  return JoinedReference(normalized_alias, normalized_path, desc)
end
Base.show(io::IO, x::JoinedReference) = print(io, "Joined(\"", x.alias, "\", \"", x.path, "\")")
# `Base.:(==)` on this type builds a PREDICATE (see the comparison methods in `operators.jl`), so
# the generic `isequal` fallback — which calls `==` and expects a Bool — would throw a TypeError.
# The struct is immutable and every field is compared by value in `hash`, so identity is the right
# answer here and it keeps `Dict`/`Set`/`unique`/`findfirst(isequal(a), v)` behaving. `FExpression`
# carries the same guard since #536. It covers `isequal` ONLY: `a in [b]` and `findfirst(==(a), v)`
# reach `==` and still throw, deliberately — #541's contract, reasoned at the `FExpression`
# `isequal` block in `operators.jl`.
Base.isequal(a::JoinedReference, b::JoinedReference) = a === b
# ...and against anything else. The comparison methods (`operators.jl`) accept several operand
# types, so without this a HETEROGENEOUS container (`isequal(handle, "d__x")`,
# `isequal(handle, CTE(...))`) would still route through `==` and throw. First argument is ours, so this is not piracy.
#
# The `::Missing` arm is NOT redundant: Base defines `isequal(::Any, ::Missing)` (missing.jl), so
# the `::Any` method alone is ambiguous with it for `isequal(handle, missing)` — Aqua's method
# ambiguity check caught exactly that. Answering `false` matches what Base's method would have
# returned, so the disambiguation changes no result.
Base.isequal(::JoinedReference, ::Any) = false
Base.isequal(::JoinedReference, ::Missing) = false

# The output/cache spelling of a joined-copy reference — `alias__path`, matching `_cte_as`'s shape
# one level up, so every `_as`-keyed consumer downstream reads a name the caller can recognise.
_joined_as(alias::AbstractString, path::AbstractString) = string(alias, "__", path)
_joined_as(ref::JoinedReference) = _joined_as(ref.alias, ref.path)

# Guard for every site that accepts a joined reference but cannot express an ordering direction.
function _reject_joined_desc(ref::JoinedReference, context::AbstractString)
  ref.desc && throw(QueryBuildError(
    "\e[4m\e[31mdesc = true\e[0m on \e[4m\e[31mJoined(\"$(ref.alias)\", \"$(ref.path)\")\e[0m is only " *
    "meaningful in \e[4m\e[32morder_by(...)\e[0m, not in $(context). Drop it here."))
  return ref
end

# #509 — the SQLOrder-specific refusal, and NOT `_reject_cte_desc(ref, "an SQLOrder")`: that
# message reads *"`desc = true` is only meaningful in order_by(...)"*, which is false here and
# actively misleading, because an `SQLOrder` IS an ordering term. What is wrong is not the place,
# it is the duplication — two spellings for one direction — so the message names the slot that
# wins instead.
function _reject_handle_desc_in_sqlorder(ref::CTEReference)
  ref.desc && throw(QueryBuildError(
    "\e[4m\e[31mdesc = true\e[0m on \e[4m\e[31mCTE(\"$(ref.name)\", \"$(ref.path)\")\e[0m cannot be " *
    "combined with \e[4m\e[32mSQLOrder\e[0m, which carries the direction in its own " *
    "\e[4m\e[32morientation\e[0m. Write \e[4m\e[32mSQLOrder(CTE(\"$(ref.name)\", " *
    "\"$(ref.path)\"); orientation = \"DESC\")\e[0m (#509)."))
  return ref
end
function _reject_handle_desc_in_sqlorder(ref::JoinedReference)
  ref.desc && throw(QueryBuildError(
    "\e[4m\e[31mdesc = true\e[0m on \e[4m\e[31mJoined(\"$(ref.alias)\", \"$(ref.path)\")\e[0m cannot " *
    "be combined with \e[4m\e[32mSQLOrder\e[0m, which carries the direction in its own " *
    "\e[4m\e[32morientation\e[0m. Write \e[4m\e[32mSQLOrder(Joined(\"$(ref.alias)\", " *
    "\"$(ref.path)\"); orientation = \"DESC\")\e[0m (#509)."))
  return ref
end

#
# SQLTypeFunction Objects (functions from sql)
#

@kwdef struct FObject <: SQLTypeFunction
  function_name::String
  # #444: `SQLTypeCTE` is admitted for the TRANSFORM path — `CTE("ev", "seen__@yyyy_mm__@lte")`
  # builds a `ToChar` over the CTE's column, and the retag puts the handle here. Aggregates hold one
  # too: `Max("ev__x")` is retagged to a `CTEReference`, and `Max(CTE("ev", "x"))` passes one in —
  # see the #444 note after `Min` in functions.jl, which records why there is no guard.
  # #878: `SubqueryObject` is admitted for the scalar functions (`Lower(Subquery(…))`, `Cast`, the
  # date transforms). Its consumers already existed — `_check_function` and `_get_select_query` have
  # arms, and `_retag_cte_string` passes it through — because the variadic family held one inside its
  # `Vector` column since #863. `_retag_cte_column`/`_retag_joined_column` have no arm, and need none:
  # they only walk the parse of a `CTE`/`Joined` path string, which cannot contain a subquery. The
  # aggregates still refuse one, at `_aggregate_operand`.
  column::Union{String,SQLTypeField,SQLTypeText,SQLTypeCTE,SQLTypeJoined,SubqueryObject,N,Vector{N},Vector{T},SQLTypeOper,SQLTypeQ,SQLTypeQor,SQLTypeF} where {N<:SQLTypeFunction,T}
  aggregate::Bool = false
  formatter::Union{Nothing,Function} = nothing # function to format the value
  _as::OptionalString = nothing
  kwargs::Dict{String,Any} = Dict{String,Any}()
end
"""
    WindowSpec <: SQLType

The `OVER (...)` clause of a window function, in structured form.

# Fields
- `partition_by::Vector` — the grouping the window restarts on. Empty means one window over
  the whole result set.
- `order_by::Vector` — the ordering inside each window, stored **as given**: a `"-points"`
  entry stays `"-points"`, and the `-` prefix is resolved to `DESC` at build time.
- `frame::Union{String,Nothing}` — an explicit frame clause, or `nothing` for the SQL default
  (`RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`). PostgreSQL only. Held in the grammar
  [`WindowOver`](@ref) documents: `WindowOver` stores its own rebuilt spelling, and a frame
  assigned here directly is parsed when the query is built, raising `InvalidValueError` if it is
  outside that grammar.

Build one with [`WindowOver`](@ref), which validates and coerces its arguments; the `@kwdef`
constructor is exported for the rare case where you want to assemble or mutate a spec
directly. The same spec can be reused across several window functions in one query.

See also [Window Functions](@ref).
"""
@kwdef mutable struct WindowSpec <: SQLType
  partition_by::Vector{WindowPartitionPart} = WindowPartitionPart[]
  order_by::Vector{WindowOrderPart} = WindowOrderPart[]
  frame::OptionalString = nothing
end
function Base.deepcopy(w::WindowSpec)
  return WindowSpec(
    partition_by=deepcopy(w.partition_by),
    order_by=deepcopy(w.order_by),
    frame=w.frame
  )
end

@kwdef struct WindowFunction <: SQLTypeFunction
  function_name::String
  column::WindowColumnPart = nothing
  over::WindowSpec
  aggregate::Bool = false
  formatter::Union{Nothing,Function} = nothing
  _as::OptionalString = nothing
  kwargs::Dict{String,Any} = Dict{String,Any}()
end

# #1698 phase 2, first slice (#1599 round 6, row 27): `SQLField.field`. The slot stays `FieldPart`, a
# union over the abstract node families, because most of its members are defined after `SQLField` and a
# field cannot name a struct defined later. What it can hold is closed all the same: these ten concrete
# types, every struct PormG defines under those families (`test/unit/test_trim_shape_pins.jl` fails on
# one that is missing). It is read through one `isa` walk, defined here after the last of them, the
# shape of #1707's slots. A call on a `FieldPart` that does not go through here dispatches at run time,
# and in a trimmed image finds nothing compiled for the member it meets: the typed read stopped at
# `_get_select_query(original::FieldPart; _as)` with a `String` (round 6, row 27).
const FieldPartNode = Union{String,SQLText,FObject,WindowFunction,FExpression,OuterRefObject,
                            SubqueryObject,ExistsObject,CTEReference,JoinedReference}

# #1698 phase 2 (#1599 round 9, row 32): `OperObject.column` is `ColumnPart`, a union of two abstract
# families, because `OperObject` is defined before `FObject` and `WindowFunction`. What it holds is these
# three concrete structs (`test/unit/test_trim_shape_pins.jl` checks it against the families). A call on the
# abstract slot is never a compileable signature and dispatched at run time: the trimmed read stopped at
# `_model_filter_key(::SQLField, …)` in the WHERE clause. Read through `_oper_column`, the reader sees a
# union of three concrete types, which a call splits statically; no walk.
const ColumnPartNode = Union{SQLField,FObject,WindowFunction}
_oper_column(o::OperObject)::ColumnPartNode = o.column

"""
    with_field_part(f, part, args...) -> f(part, args...)

`f(part, args...)` with `part` at its concrete type, for an `SQLField.field` value (`FieldPartNode`).
Any other value raises a `MethodError` naming `f` and the value (`_unlisted_node`).
"""
function with_field_part(f::F, @nospecialize(part), args::Vararg{Any,N}) where {F,N}
  part isa String && return f(part, args...)
  part isa SQLText && return f(part, args...)
  part isa FObject && return f(part, args...)
  part isa WindowFunction && return f(part, args...)
  part isa FExpression && return f(part, args...)
  part isa OuterRefObject && return f(part, args...)
  part isa SubqueryObject && return f(part, args...)
  part isa ExistsObject && return f(part, args...)
  part isa CTEReference && return f(part, args...)
  part isa JoinedReference && return f(part, args...)
  return _unlisted_node(f, part, args...)
end

# `with_field_part` for a call that used to dispatch on the `FieldPart` at run time (#1599 layer 5, group 6):
# the same ten arms, and any other value, such as a caller's own `SQLTypeFunction`, makes the call it made
# before, one dynamic call behind `@noinline`, where `with_field_part` raises. A render site reading
# `SQLField.field` at its union goes through here, so the call is made at the member's type without
# refusing what the slot's abstract families admit.
function _with_field_part_open(f::F, @nospecialize(part), args::Vararg{Any,N}) where {F,N}
  part isa String && return f(part, args...)
  part isa SQLText && return f(part, args...)
  part isa FObject && return f(part, args...)
  part isa WindowFunction && return f(part, args...)
  part isa FExpression && return f(part, args...)
  part isa OuterRefObject && return f(part, args...)
  part isa SubqueryObject && return f(part, args...)
  part isa ExistsObject && return f(part, args...)
  part isa CTEReference && return f(part, args...)
  part isa JoinedReference && return f(part, args...)
  return _with_field_part_other(f, part, args...)
end
@noinline _with_field_part_other(f::F, @nospecialize(part), args::Vararg{Any,N}) where {F,N} = f(part, args...)
# `string(part)` for an `SQLField.field` value, at the member's type: the text a message or a projection
# list printed for it, through `string` on the slot's union, a run-time dispatch.
_field_part_text(@nospecialize(part))::String = _with_field_part_open(string, part)
_is_agg(::WindowFunction) = false
# `_is_agg(x)` for a value of any type, without a dynamic call (#1599 layer 4): one arm per method of
# `_is_agg` (`test/unit/test_trim_shape_pins.jl` fails when a method is added), each calling that method.
# `FObject` and `WindowFunction` are the `SQLTypeFunction` structs PormG defines; a caller's own
# `SQLTypeFunction` takes one dynamic call to the same method, behind `@noinline` (`other`). The two
# callers read a caller's own `aggregate` slot as they always did, which differs when it does not hold a
# `Bool`: `_holds_agg` returned it through its `::Bool` (a conversion: `1` is `true`, `2` an
# `InexactError`), `_contains_agg` tested it with `&&` (a `TypeError` for anything but a `Bool`).
function _is_agg_closed(@nospecialize(x), other::F)::Bool where {F}
  x isa FExpression && return _is_agg(x)
  x isa FObject && return _is_agg(x)
  x isa WindowFunction && return _is_agg(x)
  x isa SQLTypeFunction && return other(x)
  return false   # `_is_agg(::Any)`
end
_is_agg_any(@nospecialize(x))::Bool = _is_agg_closed(x, _is_agg_other)
_agg_condition_any(@nospecialize(x))::Bool = _is_agg_closed(x, _agg_condition_other)
@noinline _is_agg_other(@nospecialize(x::SQLTypeFunction))::Bool = _is_agg(x)
@noinline _agg_condition_other(@nospecialize(x::SQLTypeFunction))::Bool = _is_agg(x) ? true : false
_is_window_expr(::WindowFunction) = true
_is_window_expr(f::FExpression) = _is_window_expr_any(f.field_name) || _is_window_expr_any(f.operand)
# #756: the keyword slots too, because that is where `When`'s `then` and `Case`'s `else` live. A
# window written directly in a branch — `Case([When(…, then = Rank(…))])` — was missed, so it was
# grouped beside an aggregate and a filter on its alias escaped #685. `_any_agg` had the same gap
# before #702. The other slots (`output_field`, a `CAST` type, an `EXTRACT` part) answer `false`.
function _is_window_expr(f::FObject)
  _is_window_expr_any(f.column) && return true
  for v in values(f.kwargs)
    _is_window_expr_any(v) && return true
  end
  return false
end
# The lists below are asked element by element through `_is_window_expr_any`, in `any`'s order: `any(f, x)`
# over an array is compiled by Base with `f` widened to `Function` and calls it dynamically (#1599 layer 4).
_is_window_expr(values::Vector) = _any_in(_is_window_expr_any, values)
# #928: and a `When` CONDITION, which sits in `FObject.column` as a `Q`/`Qor` tree or one comparison
# (`OperObject`). Without these a window there was invisible: `filter("lap__@gt" => Case([When(Rank(…) > 1,
# then = 1)]))` passed the #895 WHERE guard and failed on the server. The same four node types
# `_contains_agg` already enters. A subquery is still never entered — its windows belong to the inner
# statement.
# The view is not a `Vector`, so the terms are asked here rather than through the `Vector` method (#1698 phase 2).
_is_window_expr(q::QObject) = _any_in(_is_window_expr_any, _q_nodes(q))
_is_window_expr(q::QorObject) = _any_in(_is_window_expr_any, _q_nodes(q))
_is_window_expr(o::OperObject) = _is_window_expr(_oper_column(o)) || with_oper_value_node(_is_window_expr, o, false)
_is_window_expr(f::SQLField) = _is_window_expr(f.field)
_is_window_expr(::Any) = false
# `_is_window_expr(x)` for a value read from an abstract slot (#1599 layer 4): `FExpression`'s two sides,
# `FObject.column` and its keyword values. A call on them dispatched at run time over the methods above;
# this is one arm per method (`test/unit/test_trim_shape_pins.jl` fails when a method is added), each
# calling that method, and a vector walked in `any`'s order. `@noinline`: one compiled body for every
# caller (#1735 — a walk pays when the callee has many methods).
@noinline function _is_window_expr_any(@nospecialize(x))::Bool
  x isa WindowFunction && return true
  x isa FExpression && return _is_window_expr(x)
  x isa FObject && return _is_window_expr(x)
  x isa QObject && return _is_window_expr(x)
  x isa QorObject && return _is_window_expr(x)
  x isa OperObject && return _is_window_expr(x)
  x isa SQLField && return _is_window_expr(x)
  # `_is_window_expr(::Vector)`. A `Case`'s `When` list first, through the typed method: an `FObject` is
  # stored inline in its vector, and handing it to the unspecialized walk would box each one.
  x isa Vector{FObject} && return _any_in(_is_window_expr, x)
  x isa Vector && return _any_in_vector(_is_window_expr_any, x)
  return false   # `_is_window_expr(::Any)`
end

# #776 — does the statement AGGREGATE because of this node? Django's `contains_aggregate`.
#
# Not `_is_agg`, which answers whether the node IS an aggregate and is `false` for a window by design:
# the HAVING routing (#692, #701) and #685's window-alias refusal read it, and a filter on
# `"prev" => Lag(Sum(…))` must still be refused as a window, never routed to HAVING. `_holds_agg` is
# not it either — it sets the flag a wrapper STORES, so looking through a window there would make
# `Coalesce(Lag(Sum(…)), Value(0))` an aggregate alias by the same route.
#
# But a window over an aggregate — `LAG(SUM(…)) OVER (…)`, `RANK() OVER (PARTITION BY SUM(…) …)` —
# makes the statement aggregate all the same, so the plain columns beside it need GROUP BY. Asking
# only `_is_agg` left the flag unset, no GROUP BY printed, and SQLite collapsed the whole filter into
# one row with an arbitrary bare column. So the GROUP BY decision in `get_select_query` asks this: the
# node's own flag, or an aggregate anywhere inside a window's argument or spec, through the wrappers a
# window can sit in (`F` arithmetic, a function's argument, a `Case` branch). `order_by` is walked
# although `WindowOver` refuses a function there, because an exported `WindowSpec` is assembled
# without that check. A subquery is never entered: its aggregates belong to the inner statement.
# Depth cap as in `_holds_agg`.
#
# #1599 layer 4: one compiled body, as `_holds_agg` above. The slots it reads are abstract
# (`FExpression.field_name`/`operand`, `FObject.column`, `WindowFunction.column`), and a call on them
# dispatched at run time. Vectors and the keyword values are walked with loops, in `any`'s order.
@noinline function _contains_agg(@nospecialize(x), depth::Int = 0)::Bool
  depth > 32 && return false
  _agg_condition_any(x) && return true   # `_is_agg(x) && return true`, a non-Bool raising as it did
  x isa AbstractVector && return _any_in_vector(_contains_agg, x, depth + 1)
  x isa WindowFunction && return _contains_agg(x.column, depth + 1) ||
                                 _contains_agg(x.over.partition_by, depth + 1) ||
                                 _contains_agg(x.over.order_by, depth + 1)
  if x isa FObject
    _contains_agg(x.column, depth + 1) && return true
    for v in values(x.kwargs)
      _contains_agg(v, depth + 1) && return true
    end
    return false
  end
  x isa FExpression && return _contains_agg(x.field_name, depth + 1) || _contains_agg(x.operand, depth + 1)
  x isa Union{SQLField,SQLOrder} && return _contains_agg(x.field, depth + 1)
  x isa OperObject && return _contains_agg(_oper_column(x), depth + 1) || with_oper_value_node(_contains_agg, x, false, depth + 1)
  x isa Union{QObject,QorObject} && return _contains_agg(_q_nodes(x), depth + 1)   # #1698 phase 2: the closed view
  return false
end

# #798 — is this node an aggregate CALL, the point below which a column is aggregated rather than
# read per group? Not `_is_agg`: that is the flag a node STORES, and every wrapper sets it from its
# arguments (`_any_agg`), so `F("raceid") + Sum("points")` answers `true` while `raceid` inside it is
# still a bare column. Only the five constructors in `functions.jl` build an aggregate call; an
# aggregate added there and not here makes the #798 guard over-refuse, loudly — never wrong SQL.
# `test_aggregate_flag_propagation.jl` ties this list to `_AGG_AGGREGATES`.
const _AGGREGATE_CALLS = ("SUM", "AVG", "COUNT", "MAX", "MIN")
_is_aggregate_call(x)::Bool = x isa FObject && x.aggregate && x.function_name in _AGGREGATE_CALLS


"""
    ObjectHandler <: SQLObjectHandler

The query handler `Model.objects` returns — the object every fluent chain is built on.

Its methods are synthesized by `getproperty` rather than being real fields, which means the Julia
REPL cannot help you with them: `?query.filter` does not work (it errors, for any Julia value).
**The complete fluent reference lives on [`object`](@ref)** — type `?object` — and on the
[API reference](api.md).

```julia
query = M.Driver.objects          # an ObjectHandler
query.filter("nationality" => "Brazilian")
rows = query.values("forename", "surname").list()
```

Chainable methods mutate the handler and return it; terminal methods execute and return a result.
Use `.copy()` when you need to branch a chain without disturbing the original.
"""
mutable struct ObjectHandler <: SQLObjectHandler
  # #1615 / #1599 I4: `SQLObjectQuery`, the only query state a handler ever holds. The abstract
  # `SQLObject` slot put a dynamic dispatch behind every fluent call (`_filter!(q.object, …)`), and a
  # trimmed build had no compiled target for it (round 3 of #1600, W13).
  object::SQLObjectQuery
end
ObjectHandler(; object::SQLObjectQuery) = ObjectHandler(object)

# #1698 phase 2 (#1599 round 10, row 33): `OperObject.values`, the right-hand side of a comparison. Its
# declared type is a `UnionAll` (the `Vector{T} where T` member), so every call on the slot dispatched at
# run time, even to a callee with a single method: the trimmed read stopped at `_expression_operand(::String)`
# in `_guard_where_operand`. The slot holds two halves, read through two accessors:
#
# - the NODES: the concrete members of its node families (`SQLTypeF`, `SQLTypeFunction`, `SQLTypeCTE`,
#   `SQLTypeJoined`, `SQLObjectHandler`, `SubqueryObject`; `test/unit/test_trim_shape_pins.jl` checks the set
#   against the families), and the two vectors of nodes a filter pair can build: an `@range`/`@nrange` tuple
#   of two `F` expressions or two `OuterRef`s is stored as `[a, b]`. The tuple arm is diagonal (`Tuple{T,T}`),
#   so a mixed pair builds no vector, and a list of nodes is refused at the pair (#918). The slot's declared
#   type admits other vectors holding an `F` (`Vector{SQLTypeF}`, `Vector{Union{Int,FExpression}}`), which
#   only a hand-built `OperObject` or the internal `OP` can hold; those read as literals here. Read through `_oper_value_node`, the scalar nodes only
#   (one-method callees split over it statically; inference widens the two vector members to the abstract
#   `Vector`, so they are not in its union), or `with_oper_value_node`, which has an arm for every member and
#   both vectors (callees with many methods, and every reader a range of `F` must reach). Defined here,
#   after `ObjectHandler`, because the slot is declared before most of its members.
# - the LITERALS: open (`Number`, `Dates.TimeType`, `Dates.Period`, `Vector{T}`), so there is no closed set
#   to type them against, and every reader hands one to a field's `formatter::Function` (layer 3 of #1599),
#   which dispatches at run time whatever the literal's type. Read through `_oper_literal`, untyped on
#   purpose, until the formatter is typed (#1599 round 11's decision).
const OperValueNode = Union{FExpression,OuterRefObject,FObject,WindowFunction,CTEReference,JoinedReference,
                            ObjectHandler,SubqueryObject}
const OperValueNodes = Union{Vector{FExpression},Vector{OuterRefObject}}

"""
    _oper_value_node(o::OperObject)

The right-hand side of `o` at its concrete type when it is a node (`OperValueNode`); `nothing` when it is
a literal or a vector (`with_oper_value_node` reaches a vector of nodes).
"""
function _oper_value_node(o::OperObject)::Union{Nothing,OperValueNode}
  v = o.values
  v isa OperValueNode && return v
  return nothing
end

"""
    with_oper_value_node(f, o::OperObject, otherwise, args...)

`f(node, args...)` with the right-hand side of `o` at its concrete type when it is a node or a vector of
nodes; `otherwise` when it is a literal. For a callee with many methods, which a call over the union
`_oper_value_node` returns would not split.
"""
@noinline function with_oper_value_node(f::F, o::OperObject, otherwise, args::Vararg{Any,N}) where {F,N}
  v = o.values
  v isa FExpression && return f(v, args...)
  v isa OuterRefObject && return f(v, args...)
  v isa FObject && return f(v, args...)
  v isa WindowFunction && return f(v, args...)
  v isa CTEReference && return f(v, args...)
  v isa JoinedReference && return f(v, args...)
  v isa ObjectHandler && return f(v, args...)
  v isa SubqueryObject && return f(v, args...)
  v isa Vector{FExpression} && return f(v, args...)
  v isa Vector{OuterRefObject} && return f(v, args...)
  return otherwise
end

# The right-hand side untyped: a literal (the open half, see above), or a value passed on whole (a rebuild,
# a message).
_oper_literal(o::OperObject) = o.values

"""
    with_oper_value(f, o::OperObject, args...)

`f(value, args...)` for a walk that takes either half: a node at its concrete type (`with_oper_value_node`),
a literal untyped (`_oper_literal`).
"""
with_oper_value(f::F, o::OperObject, args::Vararg{Any,N}) where {F,N} =
  _oper_holds_node(o) ? with_oper_value_node(f, o, nothing, args...) : f(_oper_literal(o), args...)
# Does the right-hand side hold a node, or a vector of them (`with_oper_value_node`'s members)?
_oper_holds_node(o::OperObject)::Bool = (v = o.values; v isa OperValueNode || v isa OperValueNodes)

# Is the right-hand side an expression (rendered as SQL) rather than a value (bound)? A node, or a
# membership/range vector holding one. Only `isa` tests: no call on the slot.
function _oper_holds_expression(o::OperObject)::Bool
  v = o.values
  v isa OperValueNode && return true
  v isa OperValueNodes && return !isempty(v)
  return false
end

# A row's state beyond its data: the fields assigned since it was read, and the relations `prefetch_related` loaded
# for it (#2045). Only a prefetched row has one; any other keeps its dirty set in the slot itself.
mutable struct RowState
  dirty::Union{Nothing,Set{Symbol}}
  loaded::Vector{LoadedRelation}
end

"""
A model-aware row returned by `list()`, `first()`, and `get()`.

Wraps a `Dict{Symbol, Any}` and remembers which model produced it, enabling
dot-access to fields and to its relations' accessors: a many-to-many (`driver.sponsors.all()`) and a
foreign key on another model that points at this row (`driver.results.all()`). An accessor is not a
column: `keys`, `propertynames` and JSON list the stored columns only.
"""
mutable struct PormGRow
  _data::Dict{Symbol,Any}
  _model::Models.ModelType   # #1615: the concrete model type, as `SQLObjectQuery.model`
  # #1591: the fields assigned since the row was read, which `save` writes. `nothing` until the first
  # assignment (`_dirty!`): most rows are only read, and `list()` builds one per result row (#41).
  # #2045: or a `RowState`, on a row with prefetched relations. In this slot and not in a fourth, which would make
  # every row larger. Read it through `_dirty_fields` / `_dirty!`, and the relations through `_row_loaded`.
  _dirty::Union{Nothing,Set{Symbol},RowState}
end
# The public constructor copies: the caller may keep using the `Dict` it passed, and a `Dict` of a
# narrower value type has to be widened anyway.
PormGRow(data::Dict{Symbol,<:Any}, model::PormGModel) = PormGRow(Dict{Symbol,Any}(data), model, nothing)

# #1591: the constructor every read and write terminal uses. It takes OWNERSHIP of `data`, a `Dict` the
# terminal built and holds nowhere else, so the row is not copied a second time — `list()` pays it once
# per result row.
_owned_row(data::Dict{Symbol,Any}, model::PormGModel) = PormGRow(data, model, nothing)

# The dirty set, allocated on first use. `row._dirty` goes through it, so it is a live `Set` as before.
function _dirty!(row::PormGRow)::Set{Symbol}
  dirty = _dirty_fields(row)
  dirty === nothing || return dirty
  fresh = Set{Symbol}()
  _set_dirty!(row, fresh)
  return fresh
end
# The assigned fields as they are: `nothing` when none was ever assigned.
function _dirty_fields(row::PormGRow)::Union{Nothing,Set{Symbol}}
  state = getfield(row, :_dirty)
  return state isa RowState ? state.dirty : state
end
function _set_dirty!(row::PormGRow, dirty::Union{Nothing,Set{Symbol}})
  state = getfield(row, :_dirty)
  state isa RowState ? (state.dirty = dirty) : setfield!(row, :_dirty, dirty)
  return dirty
end

# What `prefetch_related` loaded for `accessor`, or `nothing` when it was not asked to (#2045). Dropped rows are still
# an entry: it remembers the database they came from.
function _row_loaded(row::PormGRow, accessor::String)::Union{Nothing,LoadedRelation}
  state = getfield(row, :_dirty)
  state isa RowState || return nothing
  for entry in state.loaded
    entry.source.accessor == accessor || continue
    entry.owner = getfield(row, :_data)     # `row._data = …` replaces it, and the key is read off what the row holds now
    return entry
  end
  return nothing
end

"""Validate a row-facing symbol against the declared-case storage keys used internally. Each `__`
segment goes through `format_fild_name`, which since #317 rewrites nothing — the name is returned
verbatim, case preserved (#57). It used to strip a leading underscore, so `row._id` reached the key
`:id`; now it reaches `:_id`, which resolves only on a model that genuinely has that field."""
function _normalize_row_symbol(sym::Symbol)::Symbol
  parts = split(String(sym), "__")
  any(isempty, parts) && throw(UnknownFieldError("Invalid projected row field '$sym'. Empty '__' path segment."))
  return Symbol(join(Models.format_fild_name.(String.(parts)), "__"))
end

# #1592: the storage key a row read looks up. A stored key is returned as it is, so a hit allocates
# nothing; only a miss is normalized, which is where the empty-segment refusal (`row.a__`) and a
# name's validation still answer. `_normalize_row_symbol` rewrites nothing since #317, so a key that
# is stored is the key it would return — it used to rebuild the Symbol on every read (a `String`, a
# `split`, a `join` and an intern) to hand back the one it was given.
_row_key(data::Dict{Symbol,Any}, key::Symbol)::Symbol = haskey(data, key) ? key : _normalize_row_symbol(key)

Base.getindex(row::PormGRow, key::Symbol) = (data = getfield(row, :_data); data[_row_key(data, key)])
# #612: `AbstractString`, not `String` — the READ side of the web-app pattern #603 was written
# around. A value goes into the query as a `SubString` out of `split(query_string, "=")` and comes
# back out of the row the same way (`row[split(cols, ",")[1]]`), which was a raw `MethodError`
# naming an internal signature. `Symbol(key)` already takes any `AbstractString`, so the annotation
# is the whole fix — nothing here needs to normalize, because the Symbol is the storage key.
Base.getindex(row::PormGRow, key::AbstractString) = row[Symbol(key)]
Base.haskey(row::PormGRow, key::Symbol) = (data = getfield(row, :_data); haskey(data, _row_key(data, key)))
Base.haskey(row::PormGRow, key::AbstractString) = haskey(row, Symbol(key))
Base.get(row::PormGRow, key::Symbol, default) = (data = getfield(row, :_data); get(data, _row_key(data, key), default))
Base.get(row::PormGRow, key::AbstractString, default) = get(row, Symbol(key), default)
Base.keys(row::PormGRow) = keys(getfield(row, :_data))
Base.values(row::PormGRow) = values(getfield(row, :_data))
Base.pairs(row::PormGRow) = pairs(getfield(row, :_data))
Base.iterate(row::PormGRow, args...) = iterate(getfield(row, :_data), args...)

function Base.getproperty(row::PormGRow, sym::Symbol)
  # These five shadow any real column of the same name. Since #317 retired the leading-underscore
  # strip, an introspected schema can genuinely carry a `_data`/`_model`/`_dirty` column — reach it
  # with `row[:_data]` (indexing skips this dispatch), not dot access.
  sym === :_data && return getfield(row, :_data)
  sym === :_model && return getfield(row, :_model)
  sym === :_dirty && return _dirty!(row)
  sym === :save && return (; show_query::Symbol=:execute) -> save(row; show_query=show_query)
  sym === :delete && return (; show_query::Symbol=:execute) -> delete(row; show_query=show_query)

  data = getfield(row, :_data)
  # #1592: a stored column is returned before anything is normalized, so `row.surname` allocates
  # nothing. Everything below is the miss path, unchanged.
  haskey(data, sym) && return data[sym]
  model = getfield(row, :_model)
  normalized = _normalize_row_symbol(sym)

  haskey(data, normalized) && return data[normalized]

  # Virtual `.pk` alias → the model's primary-key value (a real column named `pk`, if one
  # existed, would already have been returned by the `haskey` lookup above).
  normalized === :pk && return pk(row)

  if Models.has_many_to_many_accessor(model, String(normalized))
    descriptor = ManyToManyDescriptor(model, String(normalized), Models.get_many_to_many_relation(model, String(normalized)))
    return descriptor(row)
  end

  # #2045: a reverse foreign key (or OneToOne) accessor: a read-only manager over the rows that point here.
  # An accessor never equals a field's name (refused at registration), so the order against the arm below is free.
  reverse = get(model.related_objects, String(normalized), nothing)
  reverse isa Models.ReverseRelation &&
    return _reverse_manager(data, model, String(normalized), reverse, _row_loaded(row, String(normalized)))

  if haskey(model.fields, String(normalized)) && model.fields[String(normalized)] isa Models.sRelationalColumn
    # Name the DECLARED type rather than hardcoding "ForeignKey" (#418): this branch now also serves
    # `OneToOneField`, and a message that names the wrong field type sends the reader looking for a
    # declaration that isn't there. `x[2:end]` strips the struct's `s` prefix to recover the
    # constructor name the user actually typed — the same idiom as `Models._model_to_str`.
    declared_type = nameof(typeof(model.fields[String(normalized)])) |> string |> x -> x[2:end]
    throw(LazyTraversalError(
      "$(model.name).$(normalized) is a $(declared_type) that this row didn't project; " *
      "PormG does not support lazy FK access (`row.$(normalized)`). " *
      "Project it up front in `values(...)`: add `\"$(normalized)\"` for the raw key value, " *
      "or `\"$(normalized)__<field>\"` for a column from the related table — " *
      "then read it as `row[:$(normalized)]` or `row[:$(normalized)__<field>]`."
    ))
  end

  throw(UnknownFieldError("$(model.name) row has no field or accessor '$(sym)'"))
end

function Base.setproperty!(row::PormGRow, sym::Symbol, value)
  sym === :_dirty && return _set_dirty!(row, value)
  sym in (:_data, :_model) && return setfield!(row, sym, value)

  normalized = _normalize_row_symbol(sym)
  model = getfield(row, :_model)
  normalized_string = String(normalized)

  if occursin("__", normalized_string)
    fk_name = first(split(normalized_string, "__", limit=2)) |> String
    if !(haskey(model.fields, fk_name) && model.fields[fk_name] isa Models.sRelationalColumn)
      throw(QueryBuildError("Cannot assign to '$(sym)': '$(fk_name)' is not a ForeignKey or OneToOneField field on $(model.name)."))
    end
  else
    if !haskey(model.fields, normalized_string)
      throw(UnknownFieldError("$(model.name) row has no writable field '$(sym)'."))
    end
    if model.fields[normalized_string].primary_key
      throw(QueryBuildError("Cannot mutate primary key field '$(normalized)' on a PormGRow."))  # refusal-value-ok: a field name on a row
    end
  end

  getfield(row, :_data)[normalized] = value
  push!(_dirty!(row), normalized)
  return value
end

"""
    pk(row::PormGRow)
    pk(row::PormGRow, default)

Primary-key value of `row`, read through its model's declared pk column — so it works for any
pk name, not only `id`. The 1-arg form throws if the model has no single-column primary key, or
the pk column is absent from the row. The 2-arg form returns `default` in those cases instead of
throwing (for best-effort callers). A composite (multi-column) primary key has no scalar `pk`;
read the individual key columns instead.
"""
function pk(row::PormGRow)
  model = getfield(row, :_model)
  field = Models.get_model_pk_field(model)
  field === nothing && throw(QueryBuildError("$(model.name) row has no single-column primary key"))
  data = getfield(row, :_data)
  haskey(data, field) || throw(QueryBuildError("$(model.name) row is missing its primary-key column '$(field)'"))
  return data[field]
end

function pk(row::PormGRow, default)
  model = getfield(row, :_model)
  field = try
    Models.get_model_pk_field(model)     # throws on a composite (multi-column) pk
  catch
    # swallows any error, meant for the composite-pk refusal: `pk(row, default)` answers `default`.
    return default
  end
  field === nothing && return default
  data = getfield(row, :_data)
  return haskey(data, field) ? data[field] : default
end

# PormGRow overrides getproperty to expose its stored columns (plus the `save` closure) via
# dot-access. Without these overrides Julia's defaults only saw the struct's real fields
# (_data/_model/_dirty), so hasproperty(row, :id) was false even though row.id works. Report the
# stored columns so introspection, REPL tab-completion, and hasproperty stay honest and
# consistent with getproperty. (`:pk` is a synthesized alias, not listed; the real pk column is.)
function Base.propertynames(row::PormGRow, private::Bool = false)
  cols = collect(keys(getfield(row, :_data)))
  push!(cols, :save)
  push!(cols, :delete)
  private && append!(cols, (:_data, :_model, :_dirty))
  return Tuple(cols)
end

# haskey(row, ::Symbol) answers a stored key as getproperty does (#1592), and both refuse the same
# malformed name on a miss, so this matches getproperty's success set for stored columns exactly.
Base.hasproperty(row::PormGRow, sym::Symbol) =
  sym in (:save, :_data, :_model, :_dirty) || haskey(row, sym)

Tables.isrowtable(::Type{Vector{PormGRow}}) = true
Tables.columnnames(row::PormGRow) = collect(keys(getfield(row, :_data)))
Tables.getcolumn(row::PormGRow, nm::Symbol) = row[nm]


"""
    object(model::PormGModel) -> ObjectHandler

Wrap a model in an [`ObjectHandler`](@ref) — the start of every query. `M.Driver.objects` is the
idiomatic spelling; `object(M.Driver)` is the same thing as a function call.

**This docstring is the fluent-API reference.** The methods below are synthesized by
`getproperty`, so they have no bindings of their own — `?query.filter` cannot work. `?object` (or
the [API reference](api.md)) is where to look them up.

# Chainable methods

Each mutates the handler and returns it, so calls can be chained or accumulated on a variable.

- `.filter(pairs...)` — add `WHERE` conditions. Each argument may be a `Pair`, a `Q`/`Qor`, an
  operator expression, an `F` expression, or an `Exists(subquery)`. Repeated calls **accumulate**
  (ANDed), unlike `.values`/`.order_by`, which replace their previous call (#199)
- `.values(fields...)` — choose/annotate the selected columns; `"*"` selects the main table.
  **Replaces** its previous call, last-call-wins (#199). An alias (`"alias" => expr`) cannot contain
  `__`, the path separator, and raises `QueryBuildError` (#757)
- `.order_by(fields...)` — sort; prefix `-` for descending. Accepts a field path or an alias
  declared by `.values()` (#423). **Replaces** its previous call, matching Django's *each
  `order_by()` clears previous ordering* (#199)
- `.limit(n)` / `.offset(n)` — pagination, one clause each. `.limit(0)` is zero rows, as in SQL;
  `.limit(nothing)` removes a limit. A negative value or a `Bool` raises `QueryBuildError`, for
  `.page(...)` too (#1049)
- `.page(limit)` / `.page(limit, offset)` — pagination in one call; `.page(n)` sets the limit only
  and leaves any offset already on the handler in place. Those are the only two arities — anything
  else (no argument, three arguments, a non-`Integer`, a keyword) raises `QueryBuildError`, same as
  `.limit(...)` / `.offset(...)` (#272)
- `.distinct()` — add `DISTINCT`
- `.prefetch_related(relations...)` — `"name"`, or `"name" => query` for the related rows of that query only — read the related rows of every returned row in one extra query per
  relation, for the row's own accessors to answer with: `driver.sponsors.all().list()` then sends nothing.
  Names many-to-many and reverse foreign key accessors; calls **accumulate** (#2045)
- `.db("key")` — route the query to another connection pool
- `.on(path, pairs...; join_type)` — add predicates to the `ON` clause of a join path, joining it if
  nothing else in the query does.
  Adds predicates only: without `join_type` the join keeps the type derived from the relation
  itself, and an explicit one stays in effect for later `on()` calls on that path (#474)
- `.cjoin("field" => "Model"; filters, join_type)` — custom join at query time
- `.cjoin_on(model; alias, on, join_type)` — anchor-less join where `on` is the entire `ON` clause;
  `model` is the model object (`M.Driver`) or its name (`"Driver"`), and a model registered on
  another connection is refused (#488). Reference its columns with
  [`Joined(alias, column)`](@ref Joined) in any clause. Its alias may
  equal a relation name on the base model or an `on()`/`cjoin()` join path; each stays addressable,
  and both joins are emitted (#484)
- `.with("name" => subquery; join_field, join_type)` — define a CTE; call again for a second one.
  Reference its columns as `"name__column"`, or as [`CTE(name, path)`](@ref CTE). Its name may equal
  a join key and each stays addressable (#474); a name equal to a **model field** makes the shared
  `__` path raise `AmbiguousFieldError`, and the handle selects the CTE side (#492)
- every `join_type` above accepts `"INNER"`, `"LEFT"`, `"RIGHT"` or `"FULL"`; anything else,
  `"CROSS"` included, raises `QueryBuildError` at the call (#474)
- `.select_for_update(; nowait, skip_locked, no_key, of)` — `SELECT … FOR UPDATE` row lock on
  PostgreSQL (no lock clause on SQLite, where a transaction's `BEGIN IMMEDIATE` holds the write
  lock); `of` limits it to
  `"self"`, relation paths the query joins, and `cjoin_on` aliases (`FOR UPDATE OF …`)
- `.copy()` — deep copy, to branch a chain without disturbing the original

# Terminal methods

Each executes and returns a result. Every one below except `.inspect()` and `.explain()` takes
`show_query = :sql` / `:pretty` / `:dict` / `:params` to render instead of executing; `.inspect()` is
already an inspection call and takes `operation =` / `connection =` instead, and `.explain()` takes
`analyze =` / `buffers =` / `verbose =`.

- `.list()` → `Vector{PormGRow}`; `.list(:dict)` → `Vector{Dict}`; `.list(:json)` → JSON `String`
- `.list(T)` → `Vector{T}` for a struct or `NamedTuple` type `T` (the typed read, #1352); `.first(T)`,
  `.last(T)`, `.get(T, pairs...)`, `.earliest(T, f...)`, `.latest(T, f...)` likewise
- `query |> DataFrame` — preferred for analytical queries
- `.get(pairs...)` — exactly one row, or `DoesNotExist` / `MultipleObjectsReturned`
- `.first()` / `.last()` — one row or `nothing`, using the ordering already on the query
  (`.last` inverts it, falling back to primary-key descending when none is set)
- `.earliest(fields...)` / `.latest(fields...)` — **replace** the ordering with `fields`
  (ascending / descending) and take one row; at least one field is required, and an empty
  queryset raises `DoesNotExist` rather than returning `nothing`
- `.count(column = nothing; distinct = false)` / `.exists()` — checks without fetching rows
- `.aggregate(pairs...)` — whole-queryset aggregation with no `GROUP BY`; returns a `NamedTuple`
- `.create(pairs...)` — insert one row, returned as a `PormGRow`
- `.update(pairs...)` — update every matching row
- `.get_or_create(lookup...; defaults)` / `.update_or_create(lookup...; defaults)` → `(row, created)`
- `.delete()` — delete every matching row
- `.inspect()` — the [`inspect_query`](@ref) metadata `Dict`
- `.explain(; analyze = false)` — the database's plan for the `SELECT`, as an [`explain_query`](@ref) `Dict`

# Examples

```julia
using PormG, DataFrames
using PormG.Functions: Count

# Accumulate on a variable — clearest for multi-step queries
query = M.Result.objects
query.filter("driverid__surname" => "Senna", "positionorder" => 1)
query.values("raceid__year", "raceid__name", "constructorid__name")

df    = query |> DataFrame
wins  = query.count()
any_  = query.exists()
```

```julia
# Inline chain — trailing dots; a leading dot on the next line is a ParseError
podiums = M.Result.objects.
    filter("raceid__year" => 2020, "positionorder__@lte" => 3).
    values("driverid", "driverid__surname", "n" => Count("resultid")).
    order_by("-n").
    limit(10).
    list()
```

```julia
# Single-row writes — let the IDField allocate the key, then read it off the returned row
row = M.Status.objects.create("status" => "Heat shield fire")   # PormGRow
M.Status.objects.filter("statusid" => row.statusid).update("status" => "Heat shield")
```

See also [`ObjectHandler`](@ref), [`show_query`](@ref), and [Reading Data](read/index.md).
"""
function object(model::PormGModel)
  return ObjectHandler(object=SQLObjectQuery(model=model))
end


# delection

mutable struct DeletionCollector{T}
  model::PormGModel  # The main model being deleted from
  settings::PormGSettings  # Connection settings
  connection::_SQLEngine  # Database connection
  objects::Dict{PormGModel,Vector{Dict{Symbol,T}}}  # Models and their objects to delete
  # Every reverse relation with rows, child => the parents it was collected from: who is a parent, for
  # the #770 locks and the fast-delete test.
  dependencies::Dict{PormGModel,Set{PormGModel}}
  # The subset of `dependencies` that orders the DELETEs (`_orders_deletes`, #1374): what
  # `topological_sort` reads. A SET_NULL / SET_DEFAULT relation is a parent link but no ordering edge.
  delete_order::Dict{PormGModel,Set{PormGModel}}
  # One entry per cascade path, exactly like `objects` (#459 (a)). This used to hold a BARE
  # `Dict{Symbol,T}` and `handle_on_delete!` ASSIGNED into it, so a SET_NULL/SET_DEFAULT child of a
  # multi-path parent kept only the last path's scoping query and the other path's rows were never
  # written. `update_field` ORs the fragments, the way `delete_objects` does for `objects`.
  # Keyed by the column and the value written: `nothing` (SET_NULL) or the field's default (SET_DEFAULT), an `Int64` or
  # `nothing` on both relation fields that can name it; at `Any`, every lookup hashed and compared the value at run time
  # (#1599 layer 7).
  field_updates::Dict{Tuple{String,Union{Nothing,Int64,String}},Dict{PormGModel,Vector{Dict{Symbol,T}}}}  # Field updates for SET_NULL etc.
  fast_deletes::Dict{PormGModel,Vector{Dict{Symbol,T}}}  # Objects that can be deleted directly
  sorted_models::Vector{PormGModel}  # Models in deletion order
  show_query::Symbol  # Controls whether to execute or inspect; skips _exists during inspection
  # Models on the CURRENT recursion path of `find_related_objects!`, pushed on entry and popped in a
  # `finally`. Read only for its depth (`MAX_CASCADE_DEPTH`) and to name the path in the error —
  # see the guard in `deletion.jl` for why membership is deliberately NOT what is checked (#459 (b)).
  traversal_path::Vector{PormGModel}
  # The root model's self-referential CASCADE was walked by keys, level by level (#1377), so this plan
  # covers one level and does not descend that relation again.
  skip_self_cascade::Bool

  # The seeded literals below must match the field annotations. They used to disagree for
  # `field_updates` and `fast_deletes` (both were seeded `Dict{PormGModel,Dict{Symbol,String}}`),
  # which compiled only because assignment converts — so the constructor documented a shape the
  # struct did not have.
  DeletionCollector(model, settings, show_query=:execute, skip_self_cascade::Bool=false) = new{Union{String,SQLObjectHandler}}(
    model,
    settings,
    settings.connections,
    Dict{PormGModel,Vector{Dict{Symbol,Union{String,SQLObjectHandler}}}}(),
    Dict{PormGModel,Set{PormGModel}}(),
    Dict{PormGModel,Set{PormGModel}}(),
    Dict{Tuple{String,Union{Nothing,Int64,String}},Dict{PormGModel,Vector{Dict{Symbol,Union{String,SQLObjectHandler}}}}}(),
    Dict{PormGModel,Vector{Dict{Symbol,Union{String,SQLObjectHandler}}}}(),
    Vector{PormGModel}(),
    show_query,
    Vector{PormGModel}(),
    skip_self_cascade
  )
end

# An `OuterRef`'s column rendered in the outer statement (#985, #1002), under the `:outer_ref` introducer and, inside an
# ON clause, the join's right side, as `_with_render_scope(() -> _on_join_right(() -> _get_filter_query(column, instruc),
# instruc), instruc; introducer = :outer_ref)` rendered it, with no closure (#1599 layer 5): through the helpers each
# closure re-entered them from inside the render's own scopes, calls inference limits, and the trimmed
# `Exists(… OuterRef("circuitid") …)` stopped in type inference of `_on_join_right`. The same scopes in the same order,
# each restored on the way out.
function _render_outer_ref_column(column::String, instruc::InstructionObject)
  prev = instruc.scope
  instruc.scope = _with_scope(prev; introducer = :outer_ref)
  try
    side = _join_side_change(instruc, :right)
    side === nothing && return _get_filter_query(column, instruc)
    prev2 = instruc.scope
    instruc.scope = _with_scope(prev2; join_side = side)
    try
      return _get_filter_query(column, instruc)
    finally
      instruc.scope = prev2
    end
  finally
    instruc.scope = prev
  end
end


# ── The typed copy of an expression tree (#1599 layer 5) ─────────────────────────────────────────────────────────
# A CTE body (`.with(...)`) keeps its own copy of the caller's query, so the caller's later calls on it do not reach
# the CTE (#43). A body whose projection holds a node a caller can change afterwards (a `Subquery` or `Exists`, whose
# handler the caller's fluent calls change in place; a window's `WindowSpec`; a `Case`'s conditions; a mutable literal)
# took `deepcopy`, whose generic walk visits each field by run-time dispatch: a trimmed image has no code for it
# (`.with()` over such a body raised inside `deepcopy_internal`, #1828 wall 4). `_tree_copy` copies the same tree at
# each node's type, over the closed set a projection holds (`FieldPartNode`, and the operands, conditions and options
# below them): a fresh copy of every mutable node and container, the immutable strings, symbols, bits values and
# column references shared, as `deepcopy` shares nothing a caller can change. A value outside the set (a type a user
# brought) takes `deepcopy` behind one `@noinline` call, the designed open arm.
_tree_copy(x::String) = x
_tree_copy(x::Union{OuterRefObject,CTEReference,JoinedReference}) = x
# The wrapper through its one entitled copy (`Base.deepcopy(::SQLTypeField)`, which carries the memo key's slots), then
# its node copied in place of the shared one.
function _tree_copy(x::SQLField)
  y = deepcopy(x)::SQLField
  y.field = _tree_copy_part(x.field)
  return y
end
_tree_copy(x::SQLText) = SQLText(_tree_copy_value(x.field), x._as, x.custom_as)
_tree_copy(x::FObject) = FObject(x.function_name, _tree_copy_column(x.column), x.aggregate, x.formatter, x._as,
                                 _tree_copy_kwargs(x.kwargs))
_tree_copy(x::WindowFunction) = WindowFunction(x.function_name, _tree_copy_value(x.column), _tree_copy(x.over),
                                               x.aggregate, x.formatter, x._as, _tree_copy_kwargs(x.kwargs))
_tree_copy(x::FExpression) = FExpression(_tree_copy_value(x.field_name), x.operation, _tree_copy_value(x.operand),
                                         x.function_name, _tree_copy_value(x.column), x.aggregate, x._as,
                                         _tree_copy_kwargs(x.kwargs))
function _tree_copy(x::WindowSpec)
  partition = WindowPartitionPart[]
  for p in x.partition_by
    push!(partition, _tree_copy_value(p))
  end
  order = WindowOrderPart[]
  for o in x.order_by
    push!(order, _tree_copy_value(o))
  end
  return WindowSpec(partition, order, x.frame)
end
_tree_copy(x::SQLOrder) = SQLOrder(_tree_copy(x.field), x.order, x.orientation, x._as, x.nulls)
_tree_copy(x::SubqueryObject) = SubqueryObject(_tree_copy_handler(x.query))
_tree_copy(x::ExistsObject) = ExistsObject(_tree_copy_handler(x.query), x.negated)
_tree_copy(x::OperObject) = OperObject(x.operator, _tree_copy_value(_oper_literal(x)), _tree_copy_value(_oper_column(x)))
_tree_copy(x::QObject) = QObject(_tree_copy_filters(_q_terms(x)))
_tree_copy(x::QorObject) = QorObject(_tree_copy_filters(_q_terms(x)))
_tree_copy(x::Interval) = Interval(_tree_copy_value(x.period))
_tree_copy(x::PormGBytes) = PormGBytes(copy(x.bytes))

# An `SQLField`'s node, over `FieldPartNode` (#1599 slice C): one arm per member, each a static call.
function _tree_copy_part(@nospecialize(p))
  p isa String && return p
  p isa SQLText && return _tree_copy(p)
  p isa FObject && return _tree_copy(p)
  p isa WindowFunction && return _tree_copy(p)
  p isa FExpression && return _tree_copy(p)
  p isa OuterRefObject && return p
  p isa SubqueryObject && return _tree_copy(p)
  p isa ExistsObject && return _tree_copy(p)
  p isa CTEReference && return p
  p isa JoinedReference && return p
  return _tree_copy_other(p)
end

# Any value a node holds untyped (a literal, an operand, an option, an element of a column list): the nodes above at
# their types, a value nothing can change (`nothing`, `missing`, a bits value, a string or symbol, the immutable
# temporal and decimal literals) shared, a container rebuilt with each element copied, anything else the open arm.
function _tree_copy_value(@nospecialize(v))
  (v === nothing || v === missing) && return v
  v isa String && return v
  v isa Symbol && return v
  isbits(v) && return v
  v isa Union{SQLField,SQLText,FObject,WindowFunction,FExpression,SubqueryObject,ExistsObject} && return _tree_copy_node(v)
  v isa Union{OuterRefObject,CTEReference,JoinedReference} && return v
  v isa Union{OperObject,QObject,QorObject,SQLOrder,WindowSpec,Interval} && return _tree_copy_node(v)
  v isa Union{Decimals.Decimal,TimeZones.ZonedDateTime} && return v   # immutable values: shared, as a String is
  # A `CompoundPeriod` (a mutable vector of abstract `Period`s, re-sorted by its constructor at run time) takes the open
  # arm, as before: no fixture shape holds one, and its copy cannot be made at concrete types.
  v isa PormGBytes && return _tree_copy(v)
  v isa Vector{Any} && return Any[_tree_copy_value(e) for e in v]
  v isa Vector{String} && return copy(v)
  v isa Vector{FObject} && return FObject[_tree_copy(e) for e in v]
  return _tree_copy_other(v)
end
# The node arms of `_tree_copy_value`, split out so each `isa` narrows to one concrete call.
function _tree_copy_node(@nospecialize(v))
  v isa SQLField && return _tree_copy(v)
  v isa SQLText && return _tree_copy(v)
  v isa FObject && return _tree_copy(v)
  v isa WindowFunction && return _tree_copy(v)
  v isa FExpression && return _tree_copy(v)
  v isa SubqueryObject && return _tree_copy(v)
  v isa ExistsObject && return _tree_copy(v)
  v isa OperObject && return _tree_copy(v)
  v isa QObject && return _tree_copy(v)
  v isa QorObject && return _tree_copy(v)
  v isa SQLOrder && return _tree_copy(v)
  v isa WindowSpec && return _tree_copy(v)
  v isa Interval && return _tree_copy(v)
  return _tree_copy_other(v)
end

# An `FObject`'s column: one node, or a list of operands or of a `Case`'s branches.
_tree_copy_column(@nospecialize(c)) = _tree_copy_value(c)

function _tree_copy_kwargs(d::Dict{String,Any})::Dict{String,Any}
  out = Dict{String,Any}()
  for (k, v) in d
    out[k] = _tree_copy_value(v)
  end
  return out
end

function _tree_copy_filters(fs::Vector{FilterType})::Vector{FilterType}
  out = FilterType[]
  for f in fs
    push!(out, _tree_copy_value(f))
  end
  return out
end

# A nested query's handler (a `Subquery`'s, an `Exists`'): every slot copied as `_query_copy` copies it, the projection,
# the ORDER BY terms and the nested CTE bodies through the typed copy. Another handler type is the open arm.
# `.copy()` takes it too (#1684).
function _tree_copy_handler(@nospecialize(h::SQLObjectHandler))
  h isa ObjectHandler || return _tree_copy_other(h)::SQLObjectHandler
  object = getfield(h, :object)
  return ObjectHandler(object = _query_copy(object, _tree_copy_values(object), _tree_copy_order(object)))
end

# A query's projection, each node at its type.
function _tree_copy_values(object::SQLObjectQuery)::Vector{ProjectionNode}
  values = ProjectionNode[]
  for v in object.values
    push!(values, v isa SQLField ? _tree_copy(v) : _tree_copy(v::SQLText))
  end
  return values
end

# A query's ORDER BY terms, each `SQLOrder` at its type (immutable, but its `SQLField` is not).
function _tree_copy_order(object::SQLObjectQuery)::Vector{SQLTypeOrder}
  order = SQLTypeOrder[]
  for o in _order_terms(object)
    push!(order, o isa SQLOrder ? _tree_copy(o) : _tree_copy_other(o)::SQLTypeOrder)
  end
  return order
end

# The open arm: a value whose type is outside the set above, deep-copied as before, behind one dynamic call.
@noinline _tree_copy_other(@nospecialize(x)) = deepcopy(x)

# ── The typed copy of a query's filter slot (#1684) ───────────────────────────────────────────────────────────────────
# Node by node as `Base.deepcopy(::Vector{FilterNode})` copied it, each node at its type, where `deepcopy` reached an `F`
# expression, an `OuterRef` and a predicate's value or function column through its generic walk, which a trimmed image
# has no code for:
#   - a predicate (`OperObject`): its queryset value SHARED, as `Base.deepcopy(::SQLTypeOper)` shares it (a lazy
#     `__@in` queryset the caller can still extend), any other value copied at its type (`_oper_value_copy`), its
#     column copied one level when it is a field (`Base.deepcopy(::SQLTypeField)`, the field's own copy) and through
#     the tree copy when it is a function or window;
#   - a `Q` / `Qor`: rebuilt term by term, each term through this copy;
#   - an `Exists`: its handler copied (`_tree_copy`, the handler's typed copy);
#   - an `F` expression: the tree copy; an `OuterRef` (one string): shared.
function _filter_slot_copy(filter::Vector{FilterNode})::Vector{FilterNode}
  out = FilterNode[]
  for f in filter
    push!(out, with_filter_node(_filter_copy, f))
  end
  return out
end
function _filter_copy(o::OperObject)::OperObject
  v = _oper_literal(o)
  column = _oper_column_copy(_oper_column(o))
  v isa ObjectHandler && return OperObject(o.operator, v, column)
  v isa SQLObjectHandler && return _oper_with_value_other(o.operator, v, column)   # another handler type: shared too
  # The copied value's inferred type is the slot's wide union, which the call below would split at run time: the value
  # goes to the barrier untyped, and the barrier's arms rebuild the predicate at the value's type.
  return _oper_with_value(o.operator, Base.inferencebarrier(_oper_value_copy(v)), column)
end
_filter_copy(q::QObject)::QObject = QObject(_filter_terms_copy(_q_terms(q)))
_filter_copy(q::QorObject)::QorObject = QorObject(_filter_terms_copy(_q_terms(q)))
_filter_copy(x::FExpression)::FExpression = _tree_copy(x)
_filter_copy(x::OuterRefObject)::OuterRefObject = x
_filter_copy(x::ExistsObject)::ExistsObject = _tree_copy(x)
function _filter_terms_copy(fs::Vector{FilterType})::Vector{FilterType}
  out = FilterType[]
  for f in fs
    push!(out, with_filter_node(_filter_copy, _filter_node(f)))
  end
  return out
end
# A predicate's column: a field one level (its own `deepcopy` method, which shares the field's node as before), a
# function or a window through the tree copy. One method per member of the slot's three-member union, and no open arm:
# an untyped arm returning `::ColumnPartNode` compiles `convert(ColumnPartNode, ::Any)`, a call any package's new
# `convert` method invalidates (Intervals.jl's, loaded with LibPQ), which discarded the whole cached copy chain and cost
# the first `.copy()` 0.6 s with every driver loaded.
_oper_column_copy(c::SQLField)::SQLField = deepcopy(c)::SQLField
_oper_column_copy(c::FObject)::FObject = _tree_copy(c)
_oper_column_copy(c::WindowFunction)::WindowFunction = _tree_copy(c)
# A predicate's value, other than a queryset, as `deepcopy` copied it: a value nothing can change shared, a vector of
# such values copied, a `Subquery` with its handler copied, an expression or reference through the tree copy, anything
# else deep-copied behind the open arm. The predicate is rebuilt in the arm that knows the value's type, so the
# constructor call is static.
function _oper_with_value(op::String, @nospecialize(v), column::ColumnPartNode)::OperObject
  v isa String && return OperObject(op, v, column)
  v isa Int64 && return OperObject(op, v, column)
  v isa Float64 && return OperObject(op, v, column)
  v isa Bool && return OperObject(op, v, column)
  v isa Dates.Date && return OperObject(op, v, column)
  v isa Dates.DateTime && return OperObject(op, v, column)
  v isa Vector{Int64} && return OperObject(op, v, column)
  v isa Vector{String} && return OperObject(op, v, column)
  return _oper_with_value_other(op, v, column)
end
# The value is asserted at the slot's type (`_OperValues`, build_helpers.jl; it came out of one), so the constructor
# converts nothing: `convert(<slot type>, ::Any)` would be invalidated by any package's new `convert` method, as
# `_oper_column_copy` says.
@noinline _oper_with_value_other(op::String, @nospecialize(v), column::ColumnPartNode)::OperObject =
  OperObject(op, v::_OperValues, column)
function _oper_value_copy(@nospecialize(v))
  v isa String && return v
  isbits(v) && return v
  v isa Union{Decimals.Decimal,TimeZones.ZonedDateTime} && return v
  v isa Vector{Int64} && return copy(v)
  v isa Vector{String} && return copy(v)
  v isa Vector{Float64} && return copy(v)
  v isa Vector{Dates.Date} && return copy(v)
  v isa SubqueryObject && return _tree_copy(v)
  v isa Union{FExpression,FObject,WindowFunction,OuterRefObject,CTEReference,JoinedReference} && return _tree_copy_value(v)
  return _oper_value_other(v)
end
@noinline _oper_value_other(@nospecialize(v)) = deepcopy(v)
