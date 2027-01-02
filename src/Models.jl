# I want recreate the Django models in Julia
module Models
using Dates, TimeZones
using Base64
using UUIDs
import Sockets  # #28: `IPAddr` is accepted on write by the network-address fields
import JSON
import OrderedCollections
import PormG: PormGField, PormGModel, reserved_words, MODEL_OPTION_KWARGS, Migration
# Physical-table-name resolution (#59) — defined in Kernel so layer-2 Configuration can reach it too.
import PormG: model_table_name, model_has_db_table, model_is_managed
import PormG: DATETIME_FORMAT
import PormG: PormGBytes  # binary-payload wrapper the parameter collectors bind as one blob (#296)
import PormG: PormGArrayLiteral  # an ArrayField value, bound as one array-literal parameter (#28)
# #28: the element kinds an `ArrayField` dispatches on (`models/pg_array.jl`) — the canonical column
# IR's nouns (Kernel), bound into `PormG` before this module is included.
import PormG: CanonicalType, CInt32, CInt64, CFloat64, CBool, CText, CDate, CUUID, CVarChar,
              CDecimal, CDateTime, CArray, _ArrayElementKind
import PormG: _emsg  # shared TTY-aware error-message strip helper (Kernel)
import PormG: _canonical_folder_path, _folder_tag, _usable_folder_tag  # models-folder identity (#550, Kernel)
# The "same parent?" rule (#360/#390), shared with the column IR's `reference_delta` and owned by
# Kernel since #507 phase 2 — see the Comparison Tools section below. Underscore-private, so it is
# imported by name rather than arriving through `using`.
import PormG: _fk_targets_equal
# Semantic error taxonomy (#239). Models raises TWO different categories, and the split is by
# *when* the failure happens, not by which file the helper lives in:
#   ModelDefinitionError — defining a model/schema (Model, add_field!, UniqueConstraint,
#                          set_models, FK/M2M resolution).
#   InvalidValueError    — coercing a VALUE (the format_*_sql family), reached from
#                          querybuilder/value_validation.jl on the insert/update path.
#   FieldValidationError — `validate_default`, which despite living here is called only from
#                          field constructors in src/models/fields.jl to check a `default=` kwarg.
import PormG: ModelDefinitionError, InvalidValueError, FieldValidationError, InvalidConfigurationError
import PormG: PormGError, error_message  # `validate_default` keeps a converter's own refusal (#1968)
# #496's `db_default` vocabulary and normaliser (Kernel, layer 1). The field constructors validate a
# declared `db_default` here, at include step 107 — which is why these live in Kernel rather than in
# `Dialect` (step 118) beside the renderer that also reads them.
import PormG: PORTABLE_DB_DEFAULTS, canonical_db_default, db_default_is_portable,
              is_valid_db_default_sql
# #1033: what the schema reader will make of a declared `db_default` — refused when it is a literal.
import PormG: _ExpressionDefault, _db_default_read_back, _is_sql_literal_token, _pg_strip_trailing_casts
# #29: the access methods and operator-class shape `Index` validates against (Kernel, layer 1).
import PormG: INDEX_METHODS, INDEX_OPCLASS_RE
# #1021: the one writer of `to_tsvector(…)` (Kernel) — `search_vector_expression` writes an index with
# the text `Dialect` writes the query with.
import PormG: ts_lookup_document_sql, ts_vector_document_sql, ts_weighted_sql, ts_generated_document_sql,
              ts_config_name, ts_weight_name, TS_WEIGHTS
import PormG: PormGSettings, config, Configuration
import PormG: CASCADE, RESTRICT, SET_NULL, SET_DEFAULT, DO_NOTHING, PROTECT
using Printf
using Decimals


import PormG: @pormg_debug

# ---
# `public` (Julia 1.11+) — the field constructors are this module's user-facing API (#289).
#
# `Models` exports NOTHING (`names(Models) == [:Models]`) and that is deliberate: users write
# `Models.CharField(...)` qualified, as every page of `docs/src/fields.md` shows. But un-exported is
# not the same as private, and two things were reading it that way:
#   - `docs/src/api.md`'s `@autodocs` uses `Private = false`, and Documenter decides via
#     `Base.ispublic(mod, name)` against THIS module — so without these declarations every field
#     constructor silently disappears from the API reference.
#   - `names(Models)` and tooling reported the module as having no API at all.
# `public` fixes both without changing what a bare `using` brings into scope.
#
# Everything else here (`add_field!`, `ensure_model_initialized`, `validate_default`,
# `parse_timestamp_text`, …) is genuinely internal and deliberately omitted.
public ArrayField, AutoField, BigIntegerField, BinaryField, BooleanField, CharField, CIDRField, DateField,
  DateTimeField, DecimalField, DurationField, EmailField, FileField, FloatField, ForeignKey,
  GenericIPAddressField, IDField, ImageField, IntegerField, JSONField, ManyToManyField,
  OneToOneField, PasswordField, PositiveIntegerField, PositiveSmallIntegerField, SearchVectorField,
  SlugField, TextField, TimeField, URLField, UUIDField

# The module's ENTRY POINTS (#295), declared separately because they are a different category from
# the field constructors above: a field is a column, these define and register the model itself.
#
# The trap worth naming, since it costs nothing to fall into: under #289's rule a docstring alone
# publishes NOTHING. `Model` is the first call in essentially every example in `docs/src`, and
# writing its docstring without this line would leave it invisible on the API reference exactly as
# before. The two steps move together — and so does the frozen set in
# `test/unit/test_docstring_coverage.jl`, which fails if this line and that literal disagree.
#
# `ModelType`, the concrete model type, is public because every models file names it: a model is
# bound with a typed global, `Race::Models.ModelType = Models.Model(…)` (#1663, #1672). That gives
# `M.Race` a type the compiler knows, for a typed read under the JIT and no verifier row under
# `juliac --trim`, while a reload stays an ordinary assignment. The abstract `PormGModel` does not do
# the job: #1663 measured `Race::Models.PormGModel = …`, and `.objects` comes back `Any`.
public Model, ModelType, UniqueConstraint, CheckConstraint, Index, set_models, connection_key, bind!
# #1021: the text an `Index(expressions = …)` is written with to serve a full-text query.
public search_vector_expression
# #1602: the declaration a models module ends with, `Models.@models Circuit Race` — the model set
# registration reads instead of scanning the module's names.
public @models, ModelSet


#═══════════════════════════════════════════════════════════════════════════════
# SECTION: Field types (#1604)
#═══════════════════════════════════════════════════════════════════════════════
include("models/network_address.jl")
include("models/pg_array.jl")
include("models/fields.jl")

# The closed set of field types a model holds (#1604). `ModelType.fields` is typed with it, so a read of
# a slot every field struct carries with one type — `field.type::String`, `field.primary_key::Bool` —
# is a `getfield` the compiler resolves on the union, not a dynamic call on the abstract `PormGField`
# (#1599 round 3, row 13: `field.type == "TIMESTAMPTZ"` in the insert path). A `PormGField` subtype
# outside this set is refused where a model is built (`_closed_field`): PormG never documented user
# field types, and its code already treats the set as closed — a field's constructor is found from
# its struct name. A future extension point would be a deliberate API, not an open abstract type.
const AnyField = Union{sIDField, sForeignKey, sManyToManyField, sOneToOneField, sCharField,
  sIntegerField, sPositiveSmallIntegerField, sPositiveIntegerField, sBigIntegerField,
  sBooleanField, sDateField, sDateTimeField, sDecimalField, sEmailField, sPasswordField,
  sFloatField, sImageField, sTextField, sTimeField, sBinaryField, sDurationField, sUUIDField,
  sGenericIPAddressField, sCIDRField, sSearchVectorField, sURLField, sSlugField, sJSONField,
  sArrayField}

# The field, if its type is in the closed set; else the refusal naming it (#1604).
function _closed_field(model_name::AbstractString, field_name::AbstractString, field)::AnyField
  field isa AnyField && return field
  throw(ModelDefinitionError(
    "The field $(field_name) of the model $(model_name) is a $(nameof(typeof(field))), which is not " *
    "one of PormG's field types. A model holds PormG's own fields only (`Models.CharField(…)`, " *
    "`Models.ForeignKey(…)`, …); PormG has no extension point for a field type of its own."))
end

_closed_fields(model_name::AbstractString, d::AbstractDict) =
  OrderedCollections.OrderedDict{String, AnyField}(
    String(k) => _closed_field(model_name, String(k), v) for (k, v) in d)

#═══════════════════════════════════════════════════════════════════════════════
# SECTION: Core Types
#═══════════════════════════════════════════════════════════════════════════════
# The two relation structs `related_objects` holds, defined ahead of `ModelType` so its
# `related_objects` can name their union (#1604).
@kwdef struct ManyToManyRelation
  field_name::String
  # The PHYSICAL join table (#363) — `db_table` when the through model declares one, else the
  # derived/logical spelling. It was named `through_model` and carried the through model's LOGICAL
  # name on the explicit-`through=` branch, while all but one of its readers rendered it as a table:
  # `safe_table_identifier` in the four manager mutators, and both through-table slots in
  # `_insert_many_to_many_joins`. So an explicit through model with a `db_table` (every model from a
  # prefixed or multi-app Django import, #345/#346) made every read and write address a table that
  # does not exist. The name is now the contract: this slot is a table, never a model key. The one
  # reader that wanted a model reads `through_model_resolved` below instead.
  through_table::String
  owner_model::String
  owner_binding::String
  owner_pk::String
  # The two join-key axes, split (#377). `*_column` is the PHYSICAL column on the join table — the
  # only thing a renderer wants, and the only one of the pair that ever reaches SQL. `*_field` is the
  # through model's FIELD name, i.e. a key into `through_model.fields`.
  #
  # They used to be one slot that meant both. `_infer_through_field` returns a field name, which
  # equals the column exactly when that field declares no `db_column` — so on an explicit `through=`
  # a `db_column` (what every Django import writes for a legacy schema) made every join and every
  # mutator address a column that does not exist, while `QueryBuilder._m2m_has_extra_fields`, which
  # compares against `keys(through_model.fields)`, was the lone reader that wanted the field name and
  # got it by luck. Resolving into the single slot would have repaired the SQL and broken that guard
  # in the same commit — the mirror image of the trap #363 fell into on the table axis.
  #
  # Django keeps this same split, and for the same reason: `ManyToManyField.contribute_to_class`
  # binds `m2m_column_name` to the through FK's `column` (`db_column or attname`) and
  # `m2m_field_name` to its `name`.
  #
  # On the AUTO path the two hold the same string by construction, not by coincidence:
  # `synthesize_many_to_many_through_models` builds that join table FROM these names, so there is no
  # `db_column` to resolve and nothing downstream can shift. Both are REQUIRED rather than defaulted,
  # for the reason `through_model_resolved` is: a default would let a future constructor mean "no
  # db_column" by omission, which is the fail-open shape this split exists to close.
  owner_column::String
  owner_field::String
  related_model::String
  related_binding::String
  related_pk::String
  related_column::String
  related_field::String
  inverse_accessor::String
  reverse::Bool = false
  # #65: resolved model objects for the two sides, set wherever a relation is built
  # (`_relation_from_many_to_many` for the forward relation, swapped in the reverse one). REQUIRED
  # since #1601: registration resolves both sides or refuses, so the query builder reads these and
  # never looks a side up by its binding again.
  owner_model_resolved::PormGModel
  related_model_resolved::PormGModel
  # The explicit `through=` model, resolved (#363). Unlike the two slots above it has a live reader:
  # `QueryBuilder._m2m_has_extra_fields` needs the through model's FIELDS to decide whether the
  # direct mutators are allowed, and it used to recover them by re-resolving `through_model` as a
  # binding/logical name. That reflection is what made the slot's two meanings load-bearing at once;
  # recording the model the way #343 records `ReverseRelation.model_resolved` retires it.
  #
  # `nothing` here is a discriminated-union TAG — "there is no through model, the join table is
  # synthesized" — not the "resolution failed" nullability #343 argues against. That distinction is
  # what keeps the `=== nothing` branch out of the consumers: a synthesized join table is `id` + the
  # two FKs by construction (`synthesize_many_to_many_through_models`), so `nothing` answers the
  # extra-fields question outright rather than sending the caller back to a module scan. The tag is
  # exact: the slot is set on precisely the branch that resolves `field.through`, and that branch
  # throws when the reference cannot be resolved.
  #
  # REQUIRED on purpose, unlike its two neighbours — they default because #65 bolted them onto an
  # existing struct with no readers, whereas this one is the discriminant. A silent default would
  # let a future constructor mean "auto-generated" by omission, which is the fail-open hole #363
  # closed wearing a different hat.
  through_model_resolved::Union{PormGModel, Nothing}
end

# What `related_objects` stores for a REVERSE FOREIGN KEY accessor — the sibling of
# `ManyToManyRelation` above, and the other half of that Dict's value domain.
#
# It replaces a bare 4-tuple (#343). The tuple's third slot was the child's LOGICAL name, written
# through `get_model_name`, which lowercases unconditionally — so every consumer had to guess the
# Julia binding back with `uppercasefirst`, and that spelling can only ever be `Xxxxx`. A binding
# with an internal capital (`Grand_PRIX`, `TeamPrincipal`, `Pit_crewHQ`) was therefore unreachable in
# reverse, by ANY string function: since #300 the positional name is validated lowercase, so the
# information was not merely folded, it was never stored.
#
# `model_resolved` is the fix: the child model is RECORDED at registration, where `set_models`
# already holds it as the loop variable, and READ at query time. It is deliberately NOT nullable —
# there is exactly one producer and it always has the model, so a nullable slot would only invite a
# `=== nothing` fallback back into the consumers, which is the bug wearing a hat.
#
# `binding` has no reader in `src/` today, and that is a deliberate exception to the rule that killed
# the old 4th slot below. The difference is recoverability: `child_pk` is derivable from the model at
# any time, whereas the binding is derivable from NOTHING once registration ends — that is the whole
# content of #343. It is the reverse-side counterpart to `ManyToManyRelation`'s
# `owner_binding`/`related_binding`, and it is the spelling a diagnostic or a code generator has to
# print for a user to be able to type it (`M.Grand_PRIX`). Dropping it would re-create the hole.
#
# The old tuple's 4th slot (the child's own pk) is gone: nothing in `src/` ever read it, and it is
# now derivable as `get_model_pk_field(rel.model_resolved)`. Storing a derived value nothing reads is
# how the 3rd slot rotted in the first place.
@kwdef struct ReverseRelation
  fk_field::Symbol            # the FK column on the CHILD model
  target_pk::Symbol           # the column on the PARENT (this Dict's owner) that the FK references
  model_name::Symbol          # the CHILD's LOGICAL name: django_prefix-stripped and lowercased
  binding::Symbol             # the CHILD's Julia binding in `_module` — the #343 fix
  model_resolved::PormGModel  # the CHILD model itself
end

# The three declarations `Model(constraints = …, indexes = …)` takes. Only the structs live here, ahead of
# `ModelType`, because `ModelCache` below holds them in typed slots (#1687); their keyword constructors,
# with the docstrings, stay in the sections that validate them (*Model-level constraints*, *Model-level
# indexes*).
struct UniqueConstraint
  fields::Vector{String}
  name::Union{String, Nothing}
  # #934: a unique FUNCTIONAL index's members (exclusive with `fields`) and a unique PARTIAL index's
  # `WHERE` — SQL text under `Index`'s contract (#29 part 2), owned through the same hashed marker.
  expressions::Vector{String}
  condition::Union{String, Nothing}
end

struct CheckConstraint
  condition::String
  name::String
end

struct Index
  fields::Vector{String}
  name::Union{String, Nothing}
  method::String
  descending::Vector{Bool}
  opclasses::Vector{Union{String, Nothing}}
  # #29 part 2: the SQL text of a functional index's members (exclusive with `fields`) and of a
  # partial index's WHERE clause. Both are sent verbatim, the `CheckConstraint` contract.
  expressions::Vector{String}
  condition::Union{String, Nothing}
  # #934: a covering index's payload — field names, stored in the index but not part of its key.
  # PostgreSQL-only (`INCLUDE (…)`).
  include::Vector{String}
end

# An auto many-to-many join table's own unique index (#911, #1267): the declaring field's name, the two
# key columns, and the index name PormG gives it. Written once, by `synthesize_many_to_many_through_models`,
# which always knows all four.
struct AutoJoinTable
  field::String
  owner_column::String
  related_column::String
  unique_index::String
end

# The metadata a model derives, one typed slot per kind (#1687). It was a `Dict{String, Dict{String, Any}}`
# under string keys, so every read returned `Any` and each consumer dispatched at run time — a `juliac
# --trim` verifier row wherever the write, query or migration paths reach one (#1599).
#
# "Absent" is an empty slot (`nothing` for `many_to_many_auto`), which is how every reader already treated
# a missing key: no writer stores an empty list.
@kwdef mutable struct ModelCache
  # Forward many-to-many relations by accessor (`_cache_many_to_many_relation!`); the reverse ones are in
  # `related_objects`.
  many_to_many::Dict{String, ManyToManyRelation} = Dict{String, ManyToManyRelation}()
  # Set on a synthesized join table only — its presence is what marks one (`_is_auto_join_table`).
  many_to_many_auto::Union{Nothing, AutoJoinTable} = nothing
  unique_constraints::Vector{UniqueConstraint} = UniqueConstraint[]
  check_constraints::Vector{CheckConstraint} = CheckConstraint[]
  composite_indexes::Vector{Index} = Index[]
  # A model read from a database: each advanced index's live marker and comment, by index name (#29).
  composite_index_owners::Dict{String, Tuple{Union{String, Nothing}, Union{String, Nothing}}} =
    Dict{String, Tuple{Union{String, Nothing}, Union{String, Nothing}}}()
  # A model read from a database: a column's live `db_index` index names (#325, a vector since #1341).
  index::Dict{String, Vector{String}} = Dict{String, Vector{String}}()
  # Not metadata: #1250's record of the last registration scan that did not find this model, the
  # `_unbound_scan_signature` it read (see `_UNBOUND_SCAN_LOCK`). `nothing` until such a scan.
  unbound_scan::Union{Nothing, Tuple{Int, Int}} = nothing
end

# One level deep: the copy gets its own containers, so a write through either model — a relation
# registered, a slot reassigned — never reaches the other. The old dict copy shared its inner dicts;
# with every slot always present, that sharing would let a registration on the original write into a
# copy `strip_many_to_many_fields` made before it. The copy is another model, so no scan has missed it
# yet (`unbound_scan` starts empty, as a `WeakKeyDict` entry keyed by the original never covered it).
Base.copy(c::ModelCache)::ModelCache = ModelCache(
  copy(c.many_to_many), c.many_to_many_auto, copy(c.unique_constraints), copy(c.check_constraints),
  copy(c.composite_indexes), copy(c.composite_index_owners), copy(c.index), nothing)

"""
    ModelType <: PormGModel

The concrete model object — what [`Model`](@ref) returns and what `M.Driver` is. It is the only
concrete subtype of `PormGModel`. Build models with `Model(...)` rather than calling this
constructor; name the type where a model is bound, so the binding has a type the compiler can rely
on:

```julia
Driver::Models.ModelType = Models.Model(
  driverid = Models.IDField(),
  surname  = Models.CharField(max_length = 255),
)
```

Construction fills `name`, `fields` and `field_names`; the remaining slots are populated later by
[`set_models`](@ref) (directly or through `@import_models`), which is why a model used before
registration has `connect_key === nothing` and no reverse relations.

| Slot | Filled by | Holds |
|---|---|---|
| `name` | `Model(...)`, or `set_models` from the Julia binding | The table name. For a model you *declare* it is always lowercase — a positional name is rejected unless already lowercase (#300), a binding-derived one is lowercased as it is filled in. A model built by `inspectdb` introspection or the Django importer instead keeps the name read from its source, mixed case and all |
| `managed` | `Model(managed = false)` | `false` when PormG queries the table but never migrates it (#741). Default `true` |
| `fields` | `Model(...)` | Declared field name → `PormGField`, including many-to-many fields |
| `field_names` | `Model(...)` | The subset that owns a real column — many-to-many fields are excluded |
| `related_objects` | `set_models` | Reverse accessors installed by relations pointing *at* this model: accessor name → a `ReverseRelation` (a foreign key on another model) or a `ManyToManyRelation` (a many-to-many, reversed). Each carries the resolved child model, so a reverse join never re-derives a Julia binding from a name (#343) |
| `_module` / `connect_key` | `set_models` | The defining module and the connection key it registered under |
| `cache` | `set_models`, `Model(constraints = …, indexes = …)`, introspection | Derived metadata, one typed slot per kind: forward many-to-many relations, declared unique and check constraints, declared composite indexes, and what a model read from a database records about its live indexes |

`deepcopy` **shares** rather than clones (`deepcopy(model) === model`): a model is resolved schema
state treated as an immutable shared reference, and recursion would otherwise descend into
`_module::Module` and throw. The query builder relies on this — copying a query copies its state but
keeps the same model.

See also [`Model`](@ref), [`set_models`](@ref), [`UniqueConstraint`](@ref), [`Index`](@ref).
"""
@kwdef mutable struct ModelType <: PormGModel
  # `String`, not `AbstractString` (#1604): every comparison on it (`name == ""`) dispatched
  # dynamically, a `juliac --trim` run-time `MethodError` (#1599 round 3, row 8).
  name::String
  db_table::Union{String, Nothing} = nothing # explicit physical table name override (#59)
  # `false`: PormG queries the table but never migrates it — a view, or a table another system owns
  # (#741, Django's `Meta.managed`). Read through `model_is_managed`, never directly: the accessor
  # answers `true` for any `PormGModel` that does not carry the slot.
  managed::Bool = true
  # Ordered, not a `Dict`: this container decides the PHYSICAL COLUMN ORDER of every table PormG
  # creates — `create_table` and the SQLite table rebuild both iterate it. Under a plain `Dict` that
  # order came from hashing the FIELD NAMES, so a model rendered its columns in an order nobody
  # chose, and two Julia versions disagreed: 1.12.7 and 1.13.0 produced different DDL from identical
  # models, because 1.13 changed string hashing (#544). Insertion order is declaration order on the
  # kwargs path and physical database order on both introspection paths (the PostgreSQL reader
  # aggregates `ORDER BY a.attnum`, the SQLite one reads `PRAGMA table_info` in `cid` order), so
  # this field now carries the order its source already knew and used to discard.
  #
  # Fourth container in this class to be fixed, after `insert` (#97), `custom_join`/`alias_join`
  # (#449) and `ctes` (#543).
  fields::OrderedCollections.OrderedDict{String, AnyField}
  field_names::Vector{String} = [] # needed to create sql queries with joins
  # Reverse accessors: a `ReverseRelation` (a foreign key on another model) or a `ManyToManyRelation`
  # (a many-to-many, reversed) — the only two values ever stored, so the value type says so (#1604).
  related_objects::Dict{String, Union{ReverseRelation, ManyToManyRelation}} =
    Dict{String, Union{ReverseRelation, ManyToManyRelation}}()
  _module::Union{Module, Nothing} = nothing # needed to create sql queries with joins
  connect_key::Union{String, Nothing} = nothing # needed to get the connection
  # One typed slot per kind (#1687), not a `Dict{String, Dict{String, Any}}`.
  cache::ModelCache = ModelCache()
end



# Single constructor for every reverse FK/O2O relation. It served three `set_models` branches that
# differed only in the Dict KEY they wrote under (>=2 relations to one target, one with an implicit
# accessor, one with an explicit `related_name`); #396 collapsed those into `_register_reverse_accessor!`,
# which derives the key first and writes once. Before #343 the relation itself was three copies of
# one tuple literal. `Symbol(field.pk_field)` reproduces the old `field.pk_field |> Symbol` exactly,
# including the `:nothing` degenerate for a pk_field `resolve_fk_target!` could not default.
_reverse_relation(child::PormGModel, model_name::Symbol, binding::Symbol,
                  fk_field_name::AbstractString, field::PormGField) =
  ReverseRelation(
    fk_field       = Symbol(fk_field_name),
    target_pk      = Symbol(field.pk_field),
    model_name     = model_name,
    binding        = binding,
    model_resolved = child,
  )

# ── Reverse-accessor derivation and registration (#396) ────────────────────────────────────────
# The accessor a relation installs on its TARGET when the declaration names none:
#
#   one relation to that target   →  the child's logical name        (`driver`)
#   two or more                   →  `<child logical name>_<field>`  (`driver_mentor`, `driver_teammates`)
#
# The count is over EVERY relation this model declares to that target — ForeignKey, OneToOneField
# AND ManyToManyField — and it is taken BEFORE anything is registered. Both halves are the fix.
#
# Before #396 the count accumulated as `pairs(model.fields)` was walked, so in a group of N the
# field VISITED FIRST kept the bare name and the rest were suffixed. `fields` is an unordered
# `Dict`, so which one that was is hash order — and adding an unrelated field to the model rehashed
# it. Many-to-many never entered the count at all, so a self-`ForeignKey` and a self-`ManyToManyField`
# on one model both derived the bare model name: whichever registered first won, and the other
# either threw or (m2m-first) silently replaced a `ManyToManyRelation` with a `ReverseRelation`.
#
# SYMMETRIC on purpose: in a group of N, NO relation keeps the bare name. "The first one is special"
# is only definable against an order, and there is none.
#
# `<model>_<field>` rather than a stem with a trailing `_id` trimmed. Field names are unique within a
# model by construction, so this spelling is injective across the group for free; any trimming rule
# can map two distinct fields (`mentor` + `mentor_id`) onto one string and turn a working schema into
# a hard error. It is also the spelling PormG already used for the suffixed members of a multi-FK
# group, which keeps the rename in a pure-foreign-key group down to the ONE member that used to win
# the race. A group containing a `ManyToManyField` is different: many-to-many never entered the old
# count at all, so its accessor was unconditionally the bare model name and every m2m in a group of
# two or more is renamed. The upgrade-log entry states both halves.
_derived_reverse_accessor(model_name::Symbol, field_name::AbstractString, count::Int)::String =
  count > 1 ? lowercase(string(model_name, "_", field_name)) : String(model_name)

# #1601: a relation target that is a model OBJECT must belong to a registered model set — this
# module's (whose models `_register_models!` gave `_module` before this scan) or a module registered
# before it. A model in neither (one reached through `using` and not declared, #354; a bare `Model(…)`)
# would get a reverse accessor and no connection: the half-registered state #354 described. Refused
# here, naming the target and both fixes.
function _require_registered_target(model::PormGModel, field_name::AbstractString, target::PormGModel,
                                    _module::Module)::Nothing
  target._module === nothing || return nothing
  throw(ModelDefinitionError(
    "$(model.name).$(field_name) relates to the model \"$(target.name)\", which no registered models " *
    "module declares. List it in $(_module)'s `Models.@models …` line, or register the module that " *
    "declares it before this one."))
end

# One pass over `model.fields` that resolves every relation target and counts them per target, so the
# registration pass can derive an accessor that does not depend on the order it walks in (#396).
# Returns `(targets, counts)`: `targets` maps a FIELD NAME to its resolved target model; `counts` is
# keyed on the target model's IDENTITY (`IdDict`), not its logical name — two models may share a
# logical name, and they are two different reverse-accessor namespaces.
#
# `strict = true` (the `set_models` path) keeps the immediate throw of `resolve_fk_target!` on an
# unresolvable target — see the comment at that call site for why that one is never collected into
# the #303 contradiction list. It now fires before this model registers ANY of its relations rather
# than part-way through, which is a state a successful run also produces; what changed is that it no
# longer depends on hash order. `strict = false` (the `add_field!` path) resolves leniently and
# simply does not count what it cannot resolve: adding one field must not abort on an unrelated
# broken foreign key.
# `lookup` is a `Module` (`add_field!`) or a `ModelSet` (registration, #1606); untyped here only
# because `ModelSet` is defined further down this file.
function _collect_relation_targets(model::PormGModel, lookup; strict::Bool = true)
  # Concrete (#1604): `ModelType` is the only model type, and the wiring below calls
  # `_reverse_accessor_for` / `_register_reverse_accessor!` with these — on the abstract `PormGModel`
  # those calls had no compiled target in a trimmed binary (#1599 round 3, row 6).
  targets = Dict{String, ModelType}()
  counts  = IdDict{ModelType, Int}()
  for (field_name, field) in pairs(model.fields)
    target = if field isa sRelationalColumn
      resolve_fk_target!(field, field_name, model.name, lookup; strict = strict)
    elseif field isa sManyToManyField   # `isa` narrows the field union; the predicate call does not (#1604)
      # #1606: an explicit `through` named by a string is resolved here too and written back, so the
      # registrar never looks it up in a module (a trimmed image has no binding to read).
      # Each slot is read into a local and narrowed by `isa`: the slots are typed
      # `Union{Nothing, String, PormGModel}`, and a call on that (abstract) union has no compiled target
      # in a trimmed binary (#1604).
      through = field.through
      if strict && through isa AbstractString
        field.through = _declared_target(lookup, String(through), model, field_name,
                                         "ManyToManyField's through")
      elseif strict && through isa ModelType
        _require_registered_target(model, field_name, through,
                                   lookup isa ModelSet ? lookup.mod : lookup)
      end
      to = field.to
      if to isa ModelType
        to
      elseif to isa AbstractString
        # Written back when strict (registration), as `resolve_fk_target!` writes a foreign key's:
        # the query builder then reads the model, not a string it would look up by name.
        strict ? (field.to = _declared_target(lookup, String(to), model, field_name, "ManyToManyField")) :
                 _resolve_target_model(String(to), lookup)
      else
        strict && throw(ModelDefinitionError(
          "The ManyToManyField $(field_name) in the model $(model.name) names no target model."))
        nothing
      end
    else
      nothing
    end
    target isa ModelType || continue
    strict && _require_registered_target(model, field_name, target,
                                         lookup isa ModelSet ? lookup.mod : lookup)
    targets[field_name] = target
    counts[target] = get(counts, target, 0) + 1
  end
  return targets, counts
end

# Pick the accessor for one relation and announce it when PormG chose it out of a group (#396). An
# explicit `related_name` always wins and is never logged — the user already knows that name. The
# `@info` fires only for a DERIVED name in a group of two or more: a lone relation still gets the
# bare model name, which is documented and stable, and logging that would be noise on every load.
# Routed through `_emsg` so the highlight degrades off-TTY (log files, CI, structured sinks).
function _reverse_accessor_for(model::ModelType, model_name::Symbol, field_name::AbstractString,
                               field, target::ModelType, counts::IdDict{ModelType, Int})::String
  # #420. Both arms are checked here — derived or explicit, FK/O2O or many-to-many, `set_models` or
  # `add_field!` — because this funnel computes almost every accessor. Two other guards complete it,
  # and neither is redundant: `_validate_related_name` in `models/fields.jl` catches an explicit name
  # at the line the user wrote it, and `_register_many_to_many_relation!` re-checks at the WRITE,
  # because `_relation_from_many_to_many` can derive an accessor without coming through here.
  if field.related_name !== nothing
    accessor = String(field.related_name)
    _illegal_accessor_name(accessor) &&
      throw(_reverse_accessor_unaddressable(model, field_name, target, accessor, false,
                                            String(model_name)))
    return accessor
  end
  n = get(counts, target, 1)
  accessor = _derived_reverse_accessor(model_name, field_name, n)
  # A derived name inherits the field name verbatim, so a legacy column like `caused__by_id` produces
  # `<model>_caused__by_id`. Introspection must keep LOADING such a column (#317 — the `Dict`
  # constructors deliberately do not run `format_fild_name`, because refusing there aborted the whole
  # import); it is only the derived ACCESSOR that cannot exist.
  _illegal_accessor_name(accessor) &&
    throw(_reverse_accessor_unaddressable(model, field_name, target, accessor, true,
                                          String(model_name)))
  n > 1 && @info _emsg(
    "$(model.name).$(field_name) declares no related_name and is one of $(n) relations to " *
    "$(target.name); its reverse accessor is \e[31m$(accessor)\e[0m. " *
    "Set \e[1mrelated_name\e[0m on the field to choose the name yourself.")
  return accessor
end

# Who currently owns an accessor on a target model — for the collision message (#396). The three
# pre-#396 messages named the model TWICE and neither field, which on a self-relation read as "the
# model collided with itself"; naming the other end is the whole difference.
#
# A `ManyToManyRelation` reached through `related_objects` is always the REVERSED one, and
# `_reverse_many_to_many_relation` swaps the sides — so the DECLARING model is its `related_model`
# and the field that declared it is its `inverse_accessor`. The forward arm is defensive only.
_accessor_holder(rel::ReverseRelation)::String =
  "$((rel.model_resolved::ModelType).name).$(rel.fk_field)"   # typed read: `ModelType` is the only model type
_accessor_holder(rel::ManyToManyRelation)::String =
  rel.reverse ? "$(rel.related_model).$(rel.inverse_accessor)" : "$(rel.owner_model).$(rel.field_name)"
_accessor_holder(::Any)::String = "another relation"

# Shared preamble for both collision messages (#396): which relation is asking, for which name, on
# which model, and whether PormG or the user chose the name. A user who never wrote `related_name`
# must not be sent looking for an option that is not in their own source.
function _accessor_context(model::PormGModel, field_name::AbstractString,
                           target::PormGModel, accessor::AbstractString, derived::Bool)::String
  origin = derived ? " (derived — $(model.name).$(field_name) declares no related_name)" : ""
  self   = _same_model_reference(target, model) ?
    " The relation is self-referential, so both of its ends land on this one model." : ""
  return "$(model.name).$(field_name) wants the reverse accessor \e[4m\e[31m$(accessor)\e[0m on " *
         "\e[32m$(target.name)\e[0m$(origin).$(self)"
end

# The lexical rule for a reverse accessor (#420). An accessor is only ever looked up as ONE segment of
# a `__`-split path, so two shapes register cleanly and can then never be written as one:
#
#   * it CONTAINS `__` or `@` — the splitter tears it apart, and `@` opens an operator suffix;
#   * it ENDS with `_` — traversing it appends the separator, so `incidents_` reached as
#     `incidents___lap` splits into `incidents` and `_lap`, and the registered key is never probed.
#
# The second is not a style rule. It is the identical failure with the identical message: the user
# sees `the column incidents not found`, naming a fragment absent from their source.
#
# The charset half is the rule `format_fild_name` already enforces for a declared field name, and it
# has to be the same rule — an accessor and a field share ONE namespace on the target model, which is
# why `_register_reverse_accessor!` checks each against the other.
#
# Django reaches both conclusions from the same cause, as system checks run at startup rather than at
# query time: `fields.E309` ("Reverse query name '%s' must not contain '%s'") and `fields.E308`
# ("Reverse query name '%s' must not end with an underscore"). PormG has no check phase, so
# registration is the analogous moment.
_illegal_accessor_name(accessor::AbstractString)::Bool =
  occursin(r"__|@", accessor) || endswith(accessor, "_")

# Why THIS name cannot work, in its own terms (#420). Two mechanisms, one consequence, and the
# sentence has to say which applies or the remedy reads as arbitrary. Shared by every guard that
# enforces the rule — the registration funnel below, the write-time check in
# `_register_many_to_many_relation!`, the declaration-time twin in `models/fields.jl`, and the Django
# importer's own message — so the sites cannot drift: whoever trips one reads what whoever trips
# another reads. Deliberately not counted here; a number goes stale the moment a site is added.
function _accessor_illegality_reason(accessor::AbstractString)::String
  mechanism = if occursin(r"__|@", accessor)
    "\e[1m__\e[0m is the lookup-path separator and \e[1m@\e[0m opens an operator suffix, so every " *
    "resolver splits a path on them before looking the pieces up"
  else
    # Reached only when the name is legal apart from the trailing underscore, so the rendered example
    # is the user's own name rather than a generic one.
    "traversing an accessor appends the separator to it, so \e[1m$(accessor)\e[0m reached as " *
    "\e[1m$(accessor)__<column>\e[0m splits into \e[1m$(chop(accessor))\e[0m and " *
    "\e[1m_<column>\e[0m — the registered name is never the key that is looked up"
  end
  # NOT "permanently unaddressable": a reverse many-to-many accessor is still reachable as a property
  # (`Base.getproperty(::ModelType, sym)` probes `related_objects` with the WHOLE name, no splitting),
  # so the claim would be false for that one shape. What is true for every shape is that the name can
  # never be written as a lookup-path SEGMENT, which is the surface the guard exists to protect.
  return mechanism * ". Such a name registers cleanly and can then never be written as a " *
         "lookup-path segment — a query naming it reports a truncated fragment that never appears " *
         "in your own source."
end

# `model_component` is the string the accessor's MODEL half was derived from — `_derived_reverse_accessor`'s
# `model_name`, i.e. the binding, already `django_prefix`-stripped where that applies. It is passed in
# rather than recomputed from `model.name` because those two differ under a prefix, and the
# trailing-underscore branch below needs to know which component the accessor ENDS with.
function _reverse_accessor_unaddressable(model::PormGModel, field_name::AbstractString,
                                         target::PormGModel, accessor::AbstractString,
                                         derived::Bool,
                                         model_component::AbstractString)::ModelDefinitionError
  # An explicit name has one remedy. A DERIVED one has two, and which second remedy is right depends
  # on which name actually carries the fault — so say. The accessor is `<model>` for a lone relation
  # and `<model>_<field>` for a group, so "rename the field" is dead advice for most origins. Never
  # send a user looking for something that is not in their own source — the same rule
  # `_accessor_context` follows for the derived/explicit distinction.
  remedy = if !derived
    "Choose a \e[1mrelated_name\e[0m that neither contains \e[1m__\e[0m or \e[1m@\e[0m nor ends " *
    "with \e[1m_\e[0m."
  elseif !occursin(r"__|@", accessor)
    # Trailing-underscore only. The culprit is whichever component the accessor ENDS with — the field
    # for a group (`<model>_<field>`), the model for a lone relation (the accessor IS the model
    # component). That is a question about the ACCESSOR's shape, not about which name happens to end
    # in `_`: a lone relation on `Model("incident_")` with a field `caused_` has BOTH ending in `_`
    # and only the model is at fault, because the field never entered the accessor at all. Asking
    # `endswith(field_name, "_")` got that backwards and told the user to rename `caused_`, which
    # leaves the identical error in place.
    tail = accessor == model_component ? "the model name \e[1m$(model.name)\e[0m" :
                                         "the field name \e[1m$(field_name)\e[0m"
    "The trailing \e[1m_\e[0m comes from $(tail). Rename it, or give " *
    "$(model.name).$(field_name) an explicit \e[1mrelated_name\e[0m."
  else
    # `model.name` is the spelling the USER wrote, which is the right thing to name in a remedy. It is
    # not always the string the accessor was built from: with `django_prefix` set, `get_model_name`
    # strips `"<app>_"` before `_derived_reverse_accessor` sees it. When that strip eats part of a
    # `__` run, this over-attributes — `Model("ba__")` under prefix `a` derives the component `b_`,
    # so the accessor's `__` is a boundary artifact while `model.name` still looks dirty and gets
    # named. An ORDINARY app label is enough to reach it; it does not need a `__` in the prefix.
    #
    # It stays safe because over-attribution is not mis-attribution: `ba__` is still one of the two
    # strings in the user's source, and renaming it still fixes the accessor. A brute force over the
    # model/field/prefix space found no case where the real culprit goes unnamed.
    #
    # `occursin` rather than `_illegal_accessor_name` on the two components: a model named `tb_` is a
    # perfectly legal MODEL name, so asking "is this component an illegal accessor" would blame it
    # here for a fault the accessor does not have.
    model_dirty = occursin(r"__|@", String(model.name))
    field_dirty = occursin(r"__|@", field_name)
    culprit =
      model_dirty && field_dirty ? "both the model name and the field name" :
      model_dirty ? "the model name \e[1m$(model.name)\e[0m" :
      field_dirty ? "the field name \e[1m$(field_name)\e[0m" :
      "the boundary between \e[1m$(model.name)\e[0m and \e[1m$(field_name)\e[0m — one ends, or " *
      "the other begins, with \e[1m_\e[0m"
    "The separator comes from $(culprit). Rename whichever carries it, or give " *
    "$(model.name).$(field_name) an explicit \e[1mrelated_name\e[0m without \e[1m__\e[0m."
  end
  return ModelDefinitionError(
    _accessor_context(model, field_name, target, accessor, derived) *
    " But $(_accessor_illegality_reason(accessor)) $(remedy)")
end

function _reverse_accessor_taken(model::PormGModel, field_name::AbstractString, target::PormGModel,
                                 accessor::AbstractString, derived::Bool,
                                 held_by::AbstractString)::ModelDefinitionError
  return ModelDefinitionError(
    _accessor_context(model, field_name, target, accessor, derived) *
    " \e[32m$(held_by)\e[0m already holds that name there, and one accessor cannot address two " *
    "relations — one of them would be unreachable. Give $(model.name).$(field_name) an explicit " *
    "\e[1mrelated_name\e[0m.")
end

function _reverse_accessor_shadows_field(model::PormGModel, field_name::AbstractString,
                                         target::PormGModel, accessor::AbstractString,
                                         derived::Bool)::ModelDefinitionError
  return ModelDefinitionError(
    _accessor_context(model, field_name, target, accessor, derived) *
    " But \e[32m$(target.name).$(accessor)\e[0m is a FIELD of that model, and the join builder " *
    "resolves a field before a reverse accessor at every hop — so the relation would register " *
    "cleanly and then be permanently unreachable. Give $(model.name).$(field_name) an explicit " *
    "\e[1mrelated_name\e[0m.")
end

# The single guarded write for a reverse FK/O2O accessor (#396). All three pre-#396 branches did
# exactly this and differed only in the key they wrote under; only two of them checked first, and the
# unchecked one (a lone FK with no `related_name`) is how a many-to-many reverse relation got
# silently overwritten by a `ReverseRelation`.
#
# The field check is `haskey(target.fields, accessor)` VERBATIM — deliberately NOT routed through
# `_resolve_fk_short_form`. A `related_name` matching the SHORT FORM of a field (`circuit` against a
# declared `circuit_id`) is legal and load-bearing (#345), and widening this check to the short form
# would outlaw it. See `test/unit/test_complex_queries.jl` → "Short-form FK resolution defers to an
# existing reverse accessor (#345)".
function _register_reverse_accessor!(target::ModelType, accessor::AbstractString,
                                     model::ModelType, model_name::Symbol, model_binding::Symbol,
                                     field_name::AbstractString, field)::Nothing
  derived = field.related_name === nothing
  haskey(target.fields, accessor) &&
    throw(_reverse_accessor_shadows_field(model, field_name, target, accessor, derived))
  haskey(target.related_objects, accessor) &&
    throw(_reverse_accessor_taken(model, field_name, target, accessor, derived,
                                  _accessor_holder(target.related_objects[accessor])))
  target.related_objects[accessor] =
    _reverse_relation(model, model_name, model_binding, field_name, field)
  return nothing
end

# A ModelType is resolved schema state — its `fields`, `_module`, and `related_objects` are built once
# by `set_models` and treated as an immutable, SHARED reference everywhere (the query builder copies query
# state but shares the model verbatim: `SQLObjectQuery` deepcopy sets `model=obj.model`). Deep-copying a
# model is never wanted and, worse, throws: the moment recursion reaches a relation field's resolved
# `.to` (another ModelType) it descends into `_module::Module` → "deepcopy of Modules not supported".
# Override the recursion hook to SHARE — return the same model, registered in `stackdict` so its identity
# is stable across the surrounding copy. So `deepcopy(model) === model`, and any container/field that
# holds a model shares it rather than cloning the schema graph. Resolves the module-traversal throw (#157).
#
# This one hook is also what makes BOTH relation structs above deep-copy correctly, with no override
# of their own: they are immutable, every other field is a Symbol/String/Bool, and their resolved-model
# slots land here and are shared. So Base's default rebuilds a relation whose every field is `===` the
# original's — and `===` on an immutable is field-wise egality, hence `deepcopy(rel) === rel`.
# #65 shipped a hand-written `deepcopy_internal(::ManyToManyRelation, …)` that did this by hand; #157
# added the hook below, which superseded it, and #343 removed it. Do not reintroduce one for a new
# relation struct without first checking whether the default already does the job.
Base.deepcopy_internal(m::ModelType, stackdict::IdDict) = get!(stackdict, m, m)

#═══════════════════════════════════════════════════════════════════════════════
# SECTION: Management/Reflection
#═══════════════════════════════════════════════════════════════════════════════

# Every registered models module → the connection key it is bound to. The query builder groups the
# modules of one database by this value (`ctes.jl`), so it is the key for every module — registered
# by folder or, since #1606, by key — never a folder for some and a key for others. The self-heal
# re-registers each from its `ModelSet` record (`_register_again!`), which holds the folder.
const REGISTERED_MODULES = Dict{Module, String}()

#───────────────────────────────────────────────────────────────────────────────
# The declared model set (#1602)
#
# Which models a module defines is DECLARED, never discovered. Registration used to walk
# `names(module; all = true, imported = true)` and then a second pass with `usings = true` (#354),
# reading every name through `invokelatest(getfield, …)` and keeping what `isa PormGModel`. That is
# reflection a static compiler cannot follow (#1599 round 3, row 8), and action at a distance: a model
# reached through `using` registered or not depending on which pass saw it.
#
# The set is one typed global per models module, `MODEL_SET::ModelSet`, written by:
#   * the module itself, `Models.@models Circuit Race` as its last line (the Generator writes it);
#   * `@import_models` / `import_models` / `@models_module`, from the file's top-level
#     `X = Models.Model(…)` assignments, when the module does not declare one
#     (`_with_model_set`, applied to the parsed module before it is evaluated).
# A module with neither is refused at registration, naming the line to add.
#
# The set holds the MODELS themselves, captured when the `@models` line runs, and their binding
# names. A `juliac --trim` image keeps only the module bindings its compiled code references (#1599,
# measured on this branch: of `Circuit`, `Race` and the set, only `Race`, which the entry reads,
# survived), so registration reads no binding by name: the models come from the set, and a trimmed
# application hands the set over itself, `set_models(models.MODEL_SET; key)`, which references it.
# Capturing values means the line comes after the definitions, and a model rebound by hand needs the
# line run again; the Revise reload re-evaluates the whole body, so it does. Several lines merge into
# one set (`_new_model_set`). A concrete struct rather than a tuple: one typeassert makes a read of it
# from any module concrete.
#───────────────────────────────────────────────────────────────────────────────
"""
    ModelSet

The model set a models module declares: its models and their binding names, in declaration order,
the module, and the registration [`set_models`](@ref) records for it. Written by [`@models`](@ref) as
the module's typed global `MODEL_SET`, and read by `set_models` instead of scanning the module's names
(#1602). Build it with `@models`, not by hand. A `juliac --trim` application passes it to
registration itself — `set_models(models.MODEL_SET; key = "f1")` — because a trimmed image keeps
only the bindings its code references.

The record (`key`, `load_root`, `folder`) is filled by `set_models` (#1607): the connection key the
module was bound to, the root that key was loaded relative to (#857), and the models folder. It lives
in this object, created by the module's own body, so registration MUTATES it and writes nothing into
the module after it has closed. A package image saves it with the module, which is how a restored
image rebinds to the key it was imported under (#1227).
"""
mutable struct ModelSet
  mod::Module
  bindings::Vector{Symbol}
  models::Vector{ModelType}
  key::Union{Nothing, String}
  load_root::Union{Nothing, String}   # not `root`: test_memo_interface.jl reserves that field name
  folder::Union{Nothing, String}
end
ModelSet(mod::Module, bindings::Vector{Symbol}, models::Vector{ModelType}) =
  ModelSet(mod, bindings, models, nothing, nothing, nothing)

const _MODEL_SET_NAME = :MODEL_SET

# Every set registration has seen, by module (#1606): what `_model_set` answers when the binding is
# not there to read — a `juliac --trim` image drops the module bindings no compiled code references,
# and a set handed to `set_models(set; key)` is registered here. `_new_model_set` reads it to carry a
# registration record across a reload.
const REGISTERED_SETS = IdDict{Module, ModelSet}()

# The set a reload (`Utils.reload_module_contents!`) is replacing, by module, while it re-evaluates the
# module's body (#1602): the one bound `MODEL_SET` the body's first `@models` line replaces rather than
# merges into.
const _RELOADING = IdDict{Module, ModelSet}()

# What `@models` evaluates: the set of `mod`, from the values its listed bindings hold right now.
#
# Lines MERGE (#1602). A `MODEL_SET` already bound — a second `@models` line in the same body, or the
# line run again in a live module — gains the listed models in place (a binding listed again takes the
# value it holds now), so every line's models are in the set and the registration record the set
# carries stays. Before, the last line replaced the set in silence: an earlier line's models were
# neither registered nor seen by `makemigrations`, which planned them as dropped. The one exception is
# the set a reload is replacing (`_RELOADING`): the reload re-evaluates the whole body, so the set is
# rebuilt from it, and a model the edit removed leaves the set.
function _new_model_set(mod::Module, bindings::Vector{Symbol}, values::Vector)::ModelSet
  models = ModelType[]
  for (b, v) in zip(bindings, values)
    v isa ModelType || throw(ModelDefinitionError(
      "$(mod) declares `$(b)` as a model (`Models.@models`), but `$(b)` holds a " *
      "$(nameof(typeof(v))), not a `Models.Model(…)`."))
    push!(models, v)
  end
  bound = _global_or_unbound(mod, _MODEL_SET_NAME)
  if bound isa ModelSet && get(_RELOADING, mod, nothing) !== bound
    for (b, m) in zip(bindings, models)
      i = findfirst(==(b), bound.bindings)
      if i === nothing
        push!(bound.bindings, b)
        push!(bound.models, m)
      else
        bound.models[i] = m
      end
    end
    return bound
  end
  set = ModelSet(mod, copy(bindings), models)
  # A re-run of the line (the Revise reload re-evaluates the module body) builds a new set; it keeps
  # the registration the previous one recorded, so `_register_again!` still knows the key a module
  # registered by key (#1606) was bound to.
  prev = get(REGISTERED_SETS, mod, nothing)
  if prev !== nothing
    set.key, set.load_root, set.folder = prev.key, prev.load_root, prev.folder
  end
  return set
end

_is_models_macro_name(x)::Bool =
  x === Symbol("@models") ||
  (x isa GlobalRef && x.name === Symbol("@models")) ||
  (x isa Expr && x.head === :. && length(x.args) == 2 && x.args[2] isa QuoteNode &&
   x.args[2].value === Symbol("@models"))

# A call that builds a model, under any qualification: `Model(…)`, `Models.Model(…)`,
# `PormG.Models.Model(…)`, and the `ModelType(…)` constructor itself.
_is_model_ctor_name(x)::Bool = x === :Model || x === :ModelType
function _is_model_call(rhs)::Bool
  rhs isa Expr && rhs.head === :call && !isempty(rhs.args) || return false
  f = rhs.args[1]
  _is_model_ctor_name(f) && return true
  f isa GlobalRef && return _is_model_ctor_name(f.name)
  return f isa Expr && f.head === :. && length(f.args) == 2 && f.args[2] isa QuoteNode &&
         _is_model_ctor_name(f.args[2].value)
end

# `@doc`, as a docstring parses (`GlobalRef(Core, Symbol("@doc"))`) or as written (`@doc`, `Base.@doc`).
_is_doc_macro_name(x)::Bool =
  x === Symbol("@doc") ||
  (x isa GlobalRef && x.name === Symbol("@doc")) ||
  (x isa Expr && x.head === :. && length(x.args) == 2 && x.args[2] isa QuoteNode &&
   x.args[2].value === Symbol("@doc"))

# The expression a docstring documents, or `nothing` when `ex` is no docstring: `"""…""" X = …` parses
# as `Expr(:macrocall, GlobalRef(Core, Symbol("@doc")), ::LineNumberNode, doc, X = …)`.
_documented_expr(ex) =
  ex isa Expr && ex.head === :macrocall && length(ex.args) == 4 && _is_doc_macro_name(ex.args[1]) ?
    ex.args[4] : nothing

# The `module` expression `ex` is, or documents (`"""…""" module models … end`), or `nothing`.
function _module_expr(@nospecialize(ex))::Union{Nothing, Expr}
  documented = _documented_expr(ex)
  documented === nothing || return _module_expr(documented)
  return ex isa Expr && ex.head === :module ? ex : nothing
end

# The binding an assignment of a `Model(…)` call names, or `nothing`: `X = Model(…)`,
# `X::T = Model(…)`, `const X = Model(…)`, `const X::T = Model(…)`, `global X = Model(…)`,
# `global X::T = Model(…)`, and any of these under a docstring.
function _model_assignment_binding(ex)::Union{Symbol, Nothing}
  ex isa Expr || return nothing
  documented = _documented_expr(ex)
  documented === nothing || return _model_assignment_binding(documented)
  ex.head in (:const, :global) && length(ex.args) == 1 && return _model_assignment_binding(ex.args[1])
  ex.head === :(=) && length(ex.args) == 2 || return nothing
  _is_model_call(ex.args[2]) || return nothing
  lhs = ex.args[1]
  lhs isa Symbol && return lhs
  lhs isa Expr && lhs.head === :(::) && lhs.args[1] isa Symbol && return lhs.args[1]
  return nothing
end

"""
    _declared_model_bindings(body::Expr) -> Vector{Symbol}

The model bindings a module body assigns at its top level (`begin … end` blocks included, nested
modules and function bodies not), in order: each `X = Model(…)`, `X::T = Model(…)`,
`const X = Model(…)` and `global X = Model(…)`, documented or not, under any qualification of
`Model`. Syntactic: nothing is evaluated. The one
parser behind `@models_module`, `@import_models`, `import_models`, the Revise reload, the migration
planner and the Generator (#1602).
"""
function _declared_model_bindings(body::Expr)::Vector{Symbol}
  out = Symbol[]
  for ex in body.args
    if ex isa Expr && ex.head === :block
      for b in _declared_model_bindings(ex)
        b in out || push!(out, b)
      end
      continue
    end
    b = _model_assignment_binding(ex)
    b === nothing || b in out || push!(out, b)
  end
  return out
end

# A call to `include`, under any qualification (`include`, `Base.include`): the statements of the file it
# names are not in the body, so no parser can read the models it defines.
function _is_include_call(@nospecialize(ex))::Bool
  ex isa Expr && ex.head === :call && !isempty(ex.args) || return false
  f = ex.args[1]
  f === :include && return true
  f isa GlobalRef && return f.name === :include
  return f isa Expr && f.head === :. && length(f.args) == 2 && f.args[2] isa QuoteNode &&
         f.args[2].value === :include
end

# The first call in `ex` that builds a model (`Model(…)` / `ModelType(…)`, under any qualification) or
# includes a file, and the line it is on, or `nothing`. Every quoted expression is walked, whether or not
# it is evaluated: in a models module one usually is (`Core.eval(@__MODULE__, :(Race = Models.Model(…)))`,
# a macro of the file's own), and a quote kept as data is refused too — loudly, with the line to write.
# Nested modules are not walked: they declare their own set.
function _first_unread_call(@nospecialize(ex), line::LineNumberNode)::Union{Nothing, Tuple{LineNumberNode, Expr}}
  ex isa Expr || return nothing
  ex.head === :module && return nothing
  (_is_model_call(ex) || _is_include_call(ex)) && return (line, ex)
  for a in ex.args
    if a isa LineNumberNode
      line = a
      continue
    end
    found = _first_unread_call(a, line)
    found === nothing || return found
  end
  return nothing
end

"""
    _unnamed_model_call(body::Expr) -> Union{Nothing, Tuple{LineNumberNode, Expr}}

The first model a module body builds that `_declared_model_bindings` cannot name, with its line: a
`Model(…)` / `ModelType(…)` call anywhere but as the right-hand side of a top-level model assignment
of one binding — in a loop, a function, a `let`, an `@eval`, any quoted expression (evaluated by a
`Core.eval` or a macro, or kept as data), a chained `X = Y = Model(…)`, an assignment to a field —
or an `include(…)`, whose file's models the parser cannot see. `nothing` when every model call is
such an assignment, or when there is none (#1602).
"""
function _unnamed_model_call(body::Expr, line::LineNumberNode = LineNumberNode(0, :none))::Union{Nothing, Tuple{LineNumberNode, Expr}}
  for ex in body.args
    if ex isa LineNumberNode
      line = ex
      continue
    end
    ex isa Expr || continue
    _model_assignment_binding(ex) === nothing || continue
    found = ex.head === :block ? _unnamed_model_call(ex, line) :
            ex.head === :macrocall && _is_models_macro_name(ex.args[1]) ? nothing :
            _first_unread_call(ex, line)
    found === nothing || return found
  end
  return nothing
end

"""
    _generated_model_bindings(name, body::Expr) -> Vector{Symbol}

The bindings the generated declaration of module `name` lists: `_declared_model_bindings(body)`. When
the body builds a model that parser cannot name, or includes a file (`_unnamed_model_call`), it raises
`ModelDefinitionError` instead, naming the module, the call and its line, and asking for the
`Models.@models` line: the generated line would leave those models out, and a model left out of the
set is one `makemigrations` plans to drop (#1602). A body with no model call at all (the Generator's
commented template) gets the empty list.
"""
function _generated_model_bindings(name, body::Expr)::Vector{Symbol}
  bindings = _declared_model_bindings(body)
  unnamed = _unnamed_model_call(body)
  unnamed === nothing && return bindings
  line, call = unnamed
  where_ = line.line == 0 ? "" : " (line $(line.line)" *
           (line.file === :none ? "" : " of $(basename(string(line.file)))") * ")"
  listed = isempty(bindings) ? "Circuit Race" : join(bindings, " ") * " …"
  what = _is_include_call(call) ?
    "includes another file with `$(call.args[1])(…)`$(where_), and the `Models.@models` line PormG " *
    "writes for a file that has none cannot see the models that file defines" :
    "builds a model with `$(call.args[1])(…)`$(where_) that is not a top-level " *
    "`X = Models.Model(…)` assignment of one binding (it is in a loop, a function, a `let`, a " *
    "macro or an `eval`, or in a chained `X = Y = Models.Model(…)` or an assignment to a field), so " *
    "the `Models.@models` line PormG writes for a file that has none cannot name it"
  throw(ModelDefinitionError(
    "PormG: the models module `$(name)` $(what). Left out of the model set, a model is not " *
    "registered, and `makemigrations` plans to drop its table. Write the line yourself as the " *
    "module's last line, listing every model binding: `Models.@models $(listed)`."))
end

# Whether a module body already declares its model set: an `@models …` call that always runs when the
# module loads — at its top level, documented (`"""…""" Models.@models …`), or in a top-level
# `begin … end` (#1602). One that may not run — in an `if`, a quoted expression, a macro body — does
# not count: a declaration counted but never run would leave the module with no set, which the
# planner would read as declaring nothing and plan every table as dropped. For such a module the line
# is generated, and an `if` line that does run merges into it.
_declares_model_set(body::Expr)::Bool = _first_models_call(body) !== nothing

# The first `@models …` call among the statements of `ex` that always run (the top level, `begin`
# blocks, docstring wrappers), or `nothing`.
function _first_models_call(@nospecialize(ex))::Union{Nothing, Expr}
  ex isa Expr || return nothing
  ex.head === :macrocall && _is_models_macro_name(ex.args[1]) && return ex
  documented = _documented_expr(ex)
  documented === nothing || return _first_models_call(documented)
  ex.head === :block || return nothing
  for a in ex.args
    found = _first_models_call(a)
    found === nothing || return found
  end
  return nothing
end

# Whether a top-level statement assigns a model (directly, or inside a `begin … end` block).
_assigns_model(ex)::Bool =
  _model_assignment_binding(ex) !== nothing ||
  (ex isa Expr && ex.head === :block && any(_assigns_model, ex.args))

# The declaration `@models` would write for `bindings`, as an expression that needs no binding in the
# module it lands in (`GlobalRef`): an `@import_models` file need not `import PormG.Models`.
_model_set_declaration(bindings::Vector{Symbol}, line::LineNumberNode = LineNumberNode(0, :none)) =
  Expr(:macrocall, GlobalRef(Models, Symbol("@models")), line, bindings...)

"""
    _with_model_set(ex) -> ex

The `mapexpr` `@import_models` and `import_models` pass to `Base.include`, also applied by the Revise
reload and the migration planner: a `module` expression whose body declares no model set gets
`@models` with the bindings `_declared_model_bindings` finds, inserted right after the last model
assignment — not at the end, so a statement after the models that registers the module (an older
generated file's `Models.set_models(@__MODULE__, @__DIR__)`) already sees the set. Any other
expression, and a module that declares its own, is returned unchanged (#1602). A documented module (a
docstring above `module`) is treated as the module it documents. A module that builds a
model the parser cannot name is refused instead (`_generated_model_bindings`): the line would leave
it out.
"""
function _with_model_set(@nospecialize(ex))
  # A documented module, `"""…""" module models … end`, parses as a `@doc` call around the module.
  documented = _documented_expr(ex)
  documented isa Expr && documented.head === :module &&
    return Expr(:macrocall, ex.args[1], ex.args[2], ex.args[3], _with_model_set(documented))
  ex isa Expr && ex.head === :module || return ex
  body = ex.args[3]::Expr
  if _declares_model_set(body)
    _warn_undeclared_assignments(ex.args[2], body)
    return ex
  end
  args = copy(body.args)
  at = findlast(_assigns_model, args)
  declaration = _model_set_declaration(_generated_model_bindings(ex.args[2], body))
  at === nothing ? push!(args, declaration) : insert!(args, at + 1, declaration)
  return Expr(:module, ex.args[1], ex.args[2], Expr(:block, args...))
end

# A module that declares its set but assigns a top-level `X = Model(…)` the declaration leaves out:
# that model is not registered, which is what an edit that adds a model and forgets the list looks
# like. A warning, not a refusal: leaving a model out of the set is allowed.
# The bindings a body's `@models` calls list, among the statements that always run (where
# `_declares_model_set` looks).
function _listed_model_bindings!(declared::Set{Symbol}, @nospecialize(ex))::Set{Symbol}
  ex isa Expr || return declared
  if ex.head === :macrocall && _is_models_macro_name(ex.args[1])
    for a in ex.args[2:end]
      a isa Symbol && push!(declared, a)
    end
    return declared
  end
  documented = _documented_expr(ex)
  documented === nothing || return _listed_model_bindings!(declared, documented)
  ex.head === :block || return declared
  for a in ex.args
    _listed_model_bindings!(declared, a)
  end
  return declared
end

function _warn_undeclared_assignments(name, body::Expr)::Nothing
  declared = _listed_model_bindings!(Set{Symbol}(), body)
  missing_ = [b for b in _declared_model_bindings(body) if !(b in declared)]
  isempty(missing_) || @warn(
    "PormG: the models module `$(name)` assigns $(join(("`" * string(b) * "`" for b in missing_), ", ")) " *
    "with `Models.Model(…)` but its `Models.@models` line does not list " *
    (length(missing_) == 1 ? "it" : "them") * ", so registration leaves " *
    (length(missing_) == 1 ? "it" : "them") * " unbound and `makemigrations` does not see " *
    (length(missing_) == 1 ? "it" : "them") * " (it plans to drop a live table the module no longer " *
    "declares). Add " * (length(missing_) == 1 ? "it" : "them") * " to the `Models.@models` line.")
  return nothing
end

"""
    @models Circuit Race …

Declare the models a models module defines, by their bindings, as the module's last line, after the
models: it binds the module's `MODEL_SET`, a [`ModelSet`](@ref) holding those models. Registration
([`set_models`](@ref), `@import_models`) reads it instead of scanning the module (#1602):

```julia
module models
import PormG.Models

Circuit::Models.ModelType = Models.Model(circuitid = Models.IDField(), name = Models.CharField())
Race::Models.ModelType    = Models.Model(raceid = Models.IDField(),
                                         circuitid = Models.ForeignKey(Circuit, on_delete = "CASCADE"))

Models.@models Circuit Race
end
```

The Generator writes this line. `@import_models` and `@models_module` add it for you, from the file's
top-level `X = Models.Model(…)` assignments, when the module does not declare it; a module included
with plain `include` and registered with `set_models` must declare it, or registration raises
`ModelDefinitionError` naming the line to add. List a model the module reaches through `using` or
`import` to register it here. A long list may be written `Models.@models(Circuit, Race, …)` across
lines.

The line captures the models the bindings hold when it runs, so it comes after their definitions; a
model rebound by hand afterwards needs the line run again (the Revise reload re-evaluates the whole
module body, so it does). Several `@models` lines in one module, or the line run again, merge: each
adds its models to the module's set, and a binding listed again takes the value it holds then. A
model leaves the set only through PormG's reload of the file (`set_models(…; source)` with Revise
loaded, which re-evaluates the whole body) or a fresh `include` of it; Revise re-evaluating one
changed line of a package's own file merges, so it only adds. A `juliac --trim`
application registers with `Models.set_models(models.MODEL_SET; key)` (#1606).
"""
macro models(bindings...)
  for b in bindings
    b isa Symbol || throw(ArgumentError(
      "@models takes the bindings of the module's models, as bare names (`Models.@models Circuit " *
      "Race`); got `$(b)`."))
  end
  length(unique(bindings)) == length(bindings) || throw(ArgumentError(
    "@models lists a binding twice: $(join(bindings, ", "))."))
  syms = Symbol[bindings...]
  values = Expr(:vect, map(esc, bindings)...)
  # A typed global: a reload reassigns it like the model bindings, and a read of it is concrete.
  return :(global $(esc(_MODEL_SET_NAME))::$(ModelSet) =
             $(_new_model_set)($(__module__), $(QuoteNode(syms)), $(values)))
end

# A global of `mod`, or `_UNBOUND`. A direct read, in the caller's world (#1607): `juliac --trim`
# reports `invokelatest` itself ("trim verification not yet implemented for builtin
# `Core.invokelatest`"), and a trimmed binary raised a `MethodError` at the call (#1599, measured on this
# branch). A global (the set, a typed or plain model binding) is visible only from a world at least
# as new as its assignment, so registration has to RUN in such a
# world — which every caller arranges: `@import_models`' registration is its own top-level statement,
# `@models_module` registers from its module body, and the Revise reload, `import_models` and a test
# that builds a module with `Core.eval` call `set_models` through `invokelatest`.
struct _Unbound end
const _UNBOUND = _Unbound()
_global_or_unbound(mod::Module, name::Symbol) =
  isdefinedglobal(mod, name) ? getglobal(mod, name) : _UNBOUND

# The module's declared set, or `nothing`: its `MODEL_SET` binding (the current one, so a reload's new
# set wins), else the set registration last saw for it.
function _model_set(mod::Module)::Union{ModelSet, Nothing}
  s = _global_or_unbound(mod, _MODEL_SET_NAME)
  s isa ModelSet && return s
  return get(REGISTERED_SETS, mod, nothing)
end

function _undeclared_models_error(mod::Module)::ModelDefinitionError
  return ModelDefinitionError(
    "PormG cannot tell which models $(mod) defines: it declares no model set. Add " *
    "`Models.@models Circuit Race …`, naming every model binding, as the module's last line " *
    "(the Generator writes it; `@import_models` and `@models_module` add it from the file's " *
    "top-level `X = Models.Model(…)` assignments). PormG does not scan a module's names for models. " *
    "A module built by a call still in progress is not visible to that call: register it with " *
    "`Base.invokelatest(Models.set_models, mod, …)`.")
end

# The declared models, binding => model, in declaration order, read from the set — no binding is read
# (#1606). One model declared under two names is listed once, under the first.
function _declared_models(set::ModelSet)::Vector{Pair{Symbol, ModelType}}
  out = Pair{Symbol, ModelType}[]
  for (b, m) in zip(set.bindings, set.models)
    any(p -> last(p) === m, out) && continue
    push!(out, b => m)
  end
  return out
end

# The module's set, or the refusal naming the line to add.
function _require_model_set(mod::Module)::ModelSet
  set = _model_set(mod)
  set === nothing && throw(_undeclared_models_error(mod))
  return set
end

# The module form: raises when the module declares no set. `_model_set` reads `MODEL_SET` in the
# caller's world, so a module built by a call in progress is registered through `invokelatest`.
function _declared_models(mod::Module)::Vector{Pair{Symbol, ModelType}}
  set = _model_set(mod)
  set === nothing && throw(_undeclared_models_error(mod))
  return _declared_models(set)
end

# #479 — `Base.binding_module` THROWS for a name a module imports from two places ("Constant
# binding was imported from multiple modules", Julia 1.12). The module walkers that called it bare are
# gone (#1602: the model set is declared); the plain-binding warning still asks it which module owns
# a declared binding, in a module such as a test suite's `Main` that may carry such a name. An
# ambiguous name cannot be a model's owner, so it is skipped. Returns the owner module, or `nothing`
# when resolution throws.
function _binding_owner_or_nothing(modules::Module, name::Symbol)::Union{Module,Nothing}
  try
    Base.binding_module(modules, name)
  catch
    # swallows an unresolvable (ambiguous) binding: it cannot be a model, so it is skipped (above).
    nothing
  end
end

# #1671: the name under which `owner` binds `model`. An import can rename the model
# (`import .Owner: Circuit as Track`), so the importer's `binding` may not exist in `owner`. Fast path:
# `owner` holds the model under the same name. Otherwise the binding in `owner`'s own declared set
# (#1602) that holds this model. No scan of `owner`'s names: an owner that declares no set, and does
# not hold the model under the importer's name, returns `nothing`, and the warning names the binding in
# the registering module. `invokelatest` for the world-age reason `_model_set` gives.
function _owner_binding_name(owner::Module, binding::Symbol, model::PormGModel)::Union{Symbol,Nothing}
  _owner_holds(owner, binding, model) && return binding
  set = _model_set(owner)
  set === nothing && return nothing
  for (name, m) in zip(set.bindings, set.models)
    m === model && return name
  end
  return nothing
end

function _owner_holds(owner::Module, name::Symbol, model::PormGModel)::Bool
  _binding_owner_or_nothing(owner, name) === owner || return false
  return _global_or_unbound(owner, name) === model
end

"""
    get_all_models(mod::Module; symbol::Bool = false) -> Vector{Union{Symbol, PormGModel}}

The models `mod` declares (`Models.@models`, #1602), in declaration order: the models themselves, or
their bindings with `symbol = true`. A module that declares no model set has none (an empty vector);
registration is what refuses such a module. Fills an empty `name` from the binding, as registration
does.
"""
function get_all_models(modules::Module; symbol::Bool=false)::Vector{Union{Symbol, PormGModel}}
  out = Union{Symbol, PormGModel}[]
  _model_set(modules) === nothing && return out
  for (name, model) in _declared_models(modules)
    _fill_model_name!(model, name)
    push!(out, symbol ? name : model)
  end
  return out
end

# `Model(; fields...)` leaves `name` empty; registration derives it from the binding (#1602: from the
# declared binding, no longer from a scan).
function _fill_model_name!(model::ModelType, binding::Symbol)::Nothing
  model.name == "" && (model.name = format_model_name(binding))
  return nothing
end

# The models `set_models` iterates and the model → binding map it records into
# `ReverseRelation.binding` (#343), both read from the declared set (#1602). The binding cannot be
# recovered later from a model — `name` is validated lowercase (#300) — so it is captured here.
# `_declared_models` keeps the FIRST declared binding when one model is declared under two names.
_collect_models_and_bindings(mod::Module) = _collect_models_and_bindings(_require_model_set(mod))
function _collect_models_and_bindings(set::ModelSet)
  models = ModelType[]
  bindings = IdDict{ModelType, Symbol}()
  for (name, model) in _declared_models(set)
    _fill_model_name!(model, name)
    push!(models, model)
    bindings[model] = name
  end
  return models, bindings
end

function get_model_pk_field(model::PormGModel)::Union{Symbol, Nothing}
  fields::Vector{Symbol} = []
  for (field_name, field) in pairs(model.fields)
    if field.primary_key
      push!(fields, field_name |> Symbol)
    end
  end
  if length(fields) == 1
    return fields[1]
  elseif length(fields) == 0
    return nothing  
  else
    throw(ModelDefinitionError("The model $(model.name) has more than one primary key field: $(join(fields, ", "))"))
  end
end

# The connection's Django app label, or `nothing` when there is none (#345). An EMPTY string is not a
# prefix — it is the absence of one, spelled badly. The distinction matters because `Settings` is
# populated generically from `connection.yml`'s `config:` block (`hasfield(Settings, Symbol(k))` ->
# `setfield!`), so `django_prefix: ''` reaches this field, and every consumer composes
# `"$(prefix)_"`. Treating `""` as set derives `_pit_lane` for a table named `pit_lane`, and strips a
# bare `"_"` from every logical name. Before #345 the first of those was at least loud — the
# generated `Model("_pit_lane", …)` was rejected at include time by the leading-underscore guard — but
# with the prefix moved into `db_table` the file loads and every query silently reads `_pit_lane`.
function _django_app_label(settings::PormGSettings)::Union{Nothing, String}
  prefix = settings.django_prefix
  (prefix === nothing || isempty(prefix)) && return nothing
  return String(prefix)
end

function get_model_name(model::PormGModel, settings::PormGSettings, symbol::Bool=true)::Union{String, Symbol}
  value::Union{String, Symbol, Nothing} = nothing
  app_label = _django_app_label(settings)
  if app_label !== nothing
    django_prefix = """$(app_label)_"""
    value = replace(model.name, django_prefix => "") |> lowercase
  else
    value = model.name |> lowercase
  end
  if symbol
    return value |> Symbol
  else
    return value
  end
end

# ── Registration-time contradiction collector (#303) ────────────────────────────────────────
# A field declaration can contradict itself in ways only registration can see, and a database
# introspected into models can carry several at once — #292 taught PostgreSQL introspection to
# emit `on_delete` for the first time, so a legacy schema now arrives with every one of its
# SET_NULL/SET_DEFAULT mismatches intact. Both shapes are legal DDL on both backends (the
# referential action is only enforced at delete time), so they really do coexist in the wild.
# Throwing on the first turned N problems into N generate → set_models → fix one column →
# regenerate cycles, for problems that were all visible on the first pass. So `set_models`
# ACCUMULATES and raises once, with the whole list.
#
# The struct is deliberately rule-agnostic: WHERE (model, field), WHAT (`problem`), and the
# REMEDY (`fix`). It knows nothing about `on_delete`. Adding a rule is one `push!` — the struct,
# the sort key and the renderer are all untouched. It is a struct rather than a vector of
# pre-rendered sentences because a frozen sentence has no sort key and no format seam: changing
# the layout, or letting a future `check_models()`-style API consume the data, would become a
# shotgun edit across every rule.
#
# The one shape not covered is a MODEL-level rule (e.g. the multiple-primary-key check in
# `get_model_pk_field`): it would need a `field == ""` convention plus a one-line ternary in the
# renderer. Not built now — that check is raised from a different function and would be a larger
# change regardless.
struct ModelContradiction
  model::String    # model.name — where the offending field lives
  field::String    # the offending field's declared name
  problem::String  # "declares on_delete SET_NULL but has null=false"    (may carry ANSI)
  fix::String      # "Declare the field with null=true, or use ..."      (may carry ANSI)
end

# Per-field contradiction rules. Runs for every FK/O2O field `set_models` walks; each rule that
# fires appends one `ModelContradiction`. NOTHING throws here — that is the point: the walk always
# reaches the next field and the next model. Today the two rules are mutually exclusive (`on_delete`
# holds one sentinel), so a field yields at most one entry; the collector does not assume that, so a
# future rule family can add a second entry for the same field without changing this signature.
#
# `field` is left untyped for the same reason `resolve_fk_target!`'s is: `sForeignKey` and
# `sOneToOneField` — and so the `sRelationalColumn` alias over them — are defined later in the
# load order (`models/fields.jl`). The only call site already guards with
# `field isa sRelationalColumn`.
#
# `src/querybuilder/deletion.jl` keeps its own copies of both rules, for models that never pass
# through registration. Those stay per-field and IMMEDIATE on purpose — read the comment there
# before considering a merge.
function _collect_field_contradictions!(out::Vector{ModelContradiction},
                                        model::PormGModel, field_name::AbstractString, field)
  # SET_NULL needs a column that can hold NULL. Until #287 this was an `@error` log: it named the
  # problem, let the broken model through, and the contradiction resurfaced later as a mangled
  # UPDATE or a database-level constraint violation.
  if field.on_delete == SET_NULL && field.null == false
    push!(out, ModelContradiction(model.name, field_name,
      "declares on_delete SET_NULL but has null=false",
      "Declare the field with \e[1mnull=true\e[0m, or use a different on_delete."))
  end
  # The mirror image: SET_DEFAULT needs something to set. With no default, `field.default` flows
  # into update_field as a bare NULL, so SET_DEFAULT silently behaved as SET_NULL and then died
  # on the column's NOT NULL constraint.
  if field.on_delete == SET_DEFAULT && field.default === nothing
    push!(out, ModelContradiction(model.name, field_name,
      "declares on_delete SET_DEFAULT but has no default",
      "Give the field a \e[1mdefault=\e[0m, or use a different on_delete."))
  end
  return out
end

"""
    constrained_key_into_unmanaged(model, field, target) -> Bool

True when `field` — a foreign key or one-to-one on `model`, resolved to `target` — would render a
database constraint into an unmanaged model (#741). A managed model's key into an unmanaged one must
say `db_constraint = false`: the target may be a view, which a foreign key cannot reference, and even
a real table owned by another system can be dropped or rebuilt under PormG's constraint.

The ONE predicate behind both raise sites — `set_models` (as a collected `ModelContradiction`) and
the migration planner (as `InvalidMigrationError`, because `makemigrations` never calls
`set_models`). A key FROM an unmanaged model is never checked: its table is never migrated, so its
constraints are never rendered.
"""
function constrained_key_into_unmanaged(model::PormGModel, field, target)::Bool
  target isa PormGModel || return false
  return model_is_managed(model) && !model_is_managed(target) && field.db_constraint
end

# Message pieces shared by both raise sites of `constrained_key_into_unmanaged`, so the two stay
# worded alike.
_unmanaged_key_problem(target::PormGModel) =
  "is a constrained foreign key into the unmanaged model '$(target.name)'"
const _UNMANAGED_KEY_FIX =
  "Declare it with \e[1mdb_constraint = false\e[0m — an unmanaged model's table is never migrated " *
  "and may be a view, which a foreign key cannot reference."

# #741's `set_models` half. Separate from `_collect_field_contradictions!` because it needs the
# RESOLVED target, which that collector's signature does not carry.
function _collect_unmanaged_target_contradiction!(out::Vector{ModelContradiction}, model::PormGModel,
                                                  field_name::AbstractString, field, target::PormGModel)
  constrained_key_into_unmanaged(model, field, target) || return out
  push!(out, ModelContradiction(model.name, field_name, _unmanaged_key_problem(target), _UNMANAGED_KEY_FIX))
  return out
end

# A key's default before its target is known (#2081): an integer, or the text of any other value. `"7"` is the integer, as it
# always was, and `"007"` stays text, because a text key holds its zeros. `_settle_key_default!` decides, once the target is known.
format_key_default(x::Integer)::Int64 = format2int64(x)
function format_key_default(x::AbstractString)::Union{Int64,String}
  number = tryparse(Int64, x; base = 10)
  return number !== nothing && string(number) == x ? number : String(x)
end
format_key_default(x::Union{Date, DateTime, ZonedDateTime, Time, UUIDs.UUID, AbstractFloat})::String = string(x)

# The default as the referenced field itself would hold it, so the DDL prints `'14:30:00'` for `default = "14:30"`, as the field does: a
# row filled with any other spelling would match no parent. Read by the converter of that field's constructor, with its checks, and not by
# the constructor: `set_models` runs this, and a trimmed image (`juliac --trim`) has no code for a constructor's keywords.
function held_default(field::AnyField)
  default = field.default
  (default isa String && field isa sRelationalColumn) || return default
  ends = value_field(field)
  try
    if ends isa sDateTimeField
      held = normalize_datetime_default(default)
      _check_default_year(held, "DateTimeField")
      return held
    elseif ends isa sDateField
      day = normalize_date_default(default)
      _check_default_year(day, "DateField")
      return day
    elseif ends isa sDecimalField
      number = format2decimal(default)
      reason = _decimal_default_bounds(number, ends.max_digits, ends.decimal_places)
      reason === nothing || throw(FieldValidationError(reason))
      return number
    end
    ends isa sTimeField && return normalize_time_default(default)
    ends isa sDurationField && return format_duration_sql(default)
    ends isa sFloatField && return format2float64(default)
    ends isa sCIDRField && return _network_default("CIDRField", default, format_cidr_sql)
    ends isa sGenericIPAddressField && return ends.unpack_ipv4 ?
      _network_default("GenericIPAddressField", default, format_inet_unpacked_sql, ends.protocol) :
      _network_default("GenericIPAddressField", default, format_inet_sql, ends.protocol)
  catch e
    (e isa PormGError || e isa InterruptException || e isa StackOverflowError) && rethrow()
    throw(FieldValidationError("it is not a value of that field"))   # a raw parse error is no reason written for the caller
  end
  return default
end

# The default as the referenced field's value, or the contradiction it is.
@noinline function _settle_key_default!(out::Vector{ModelContradiction}, model::PormGModel, field_name::AbstractString,
                                        @nospecialize(field::sRelationalColumn), @nospecialize(referenced::AnyField))
  default = field.default
  default === nothing && return out
  try
    if holds_integers(referenced)
      default isa Int64 || (field.default = format2int64(default))
    else
      text = string(default)
      formatted = apply_formatter(referenced.formatter, text)
      limit = hasproperty(referenced, :max_length) ? referenced.max_length : nothing
      limit isa Integer && length(text) > limit && throw(FieldValidationError("the value is longer than max_length = $(limit)"))
      field.default = formatted isa String && referenced.type in ("DATE", "UUID") ? formatted : text
      held_default(field)                                 # the field's own checks: a decimal's width, an address
    end
  catch e
    e isa PormGError || rethrow()
    push!(out, ModelContradiction(model.name, field_name,
      "has a default that the field it references cannot hold: $(_refusal_text(e))",
      "Give it a value of that field, a $(string(nameof(typeof(referenced)))[2:end])."))
  end
  return out
end

# #2081: what a key's reference must be for the key to have a type: a field of the target, reached without coming back to a
# key already passed. Asked once every target is resolved, by `set_models` and by the migration commands, which load models
# without it. A target declared in another module that is not registered yet is not followed further.
@noinline _refusal_text(@nospecialize(e::PormGError))::String =
  e isa FieldValidationError ? error_message(e) : e isa InvalidValueError ? error_message(e) : _refusal_text_other(e)
@noinline _refusal_text_other(@nospecialize(e))::String = error_message(e)

function _collect_key_chain_contradiction!(out::Vector{ModelContradiction}, model::PormGModel,
                                           field_name::AbstractString, field::AnyField)
  passed = Set{UInt}()   # by identity; a closure over `at` would box it
  at = field
  while at isa sRelationalColumn
    if objectid(at) in passed
      push!(out, ModelContradiction(model.name, field_name,
        "references a key that leads back to itself, so the column has no type",
        "Point one of the keys at a field that is not a key: pk_field = \"<field>\"."))
      return out
    end
    push!(passed, objectid(at))
    target = at.to
    target isa ModelType || return out
    pk = at.pk_field
    pk === nothing && return out
    name = referenced_field_name(target, String(pk))
    if name === nothing
      at === field && push!(out, ModelContradiction(model.name, field_name,
        "names pk_field = \"$(pk)\", and $(target.name) has no such field or column",
        "Name one of its fields: $(join(target.field_names::Vector{String}, ", "))."))
      return out
    end
    at = target.fields[name]
  end
  _settle_key_default!(out, model, field_name, field, at)
  return out
end

"""
    _render_contradictions(cs::Vector{ModelContradiction}, mod::Module) -> String

Compose every collected contradiction into ONE error message (#303). Returns the `String`; the
call site wraps it in `ModelDefinitionError` so the thrown type is named where it is thrown (see
`src/querybuilder/error_funnels.jl` — a helper that only maps a message to a type is an alias,
not an abstraction).

**Ordering is fixed here, not by the caller.** `set_models` walks `pairs(model.fields)`, which is
`Dict` hash order and carries no meaning, so entries are sorted by `(model, field, problem)`
before rendering. The third key is load-bearing since #741: the two `on_delete` rules are mutually
exclusive on one field, but the unmanaged-target rule (`_collect_unmanaged_target_contradiction!`)
can fire alongside either, so `(model, field)` alone no longer orders two entries for the same
field. The key keeps the order *total* and the message byte-stable. `model.field_names` is deliberately NOT the order — it defaults to empty on a
hand-built `ModelType` and is itself hash-ordered from the `Model(name, ::Dict)` constructors, so
it is a meaningful order only sometimes. `sort` (not `sort!`) because this runs on the error path and must not reorder a vector
the caller — or a debugger stopped at the throw — still holds.

The line prefix stays ANSI-free on purpose: `showerror` prints `.msg` verbatim and `.msg` keeps
its escapes in color mode, so an escape wedged into the prefix would break anything matching on
line structure.

Pure — no globals, no side effects — so the ordering guarantee is unit-testable by handing it
contradictions in deliberately wrong order (`test/unit/test_alignment_sqlite.jl`). That test is
the only thing that fails if the sort is dropped: `Dict` iteration is deterministic for a fixed
insertion sequence, so going through `set_models` would not reliably notice.
"""
function _render_contradictions(cs::Vector{ModelContradiction}, mod::Module)::String
  ordered = sort(cs; by = c -> (c.model, c.field, c.problem))
  n = length(ordered)
  header = n == 1 ?
    "set_models($(nameof(mod))) rejected the models: 1 contradictory field declaration." :
    "set_models($(nameof(mod))) rejected the models: $(n) contradictory field declarations — " *
    "every one found is listed below, so they can be fixed in a single pass."
  return header * join("\n  → \e[4m\e[31m$(c.model).$(c.field)\e[0m $(c.problem) — " *
                       "the schema contradicts itself. $(c.fix)" for c in ordered)
end

"""
    _resolve_connect_key(path::AbstractString, config) -> Union{String, Nothing}

Resolve a models folder to the key of an already-loaded connection, or `nothing` when nothing
matches. Three rules, all aimed at the same failure — a model bound to the wrong database with
nothing logged.

**Ranked, not raced (#550).** A match on the resolved path is stronger evidence than a match on the
folder's final component, so every candidate is collected and the strongest rank wins. The loop
this replaced OR'd both conditions together and `break`ed on the first `config` entry satisfying
either — and `config` is a `Dict`, so a folder-name match on an earlier-hashed key beat an exact
path match on a later one. Which database a model reached was decided by hash order.

**Explicit beats implicit (#550, recorded since #553).** When one rank holds several candidates, an
entry minted by the implicit load below loses to one the application loaded itself. `set_models`
registers the implicit entry under the caller's own path, with the environment taken from
`PORMG_ENV`/`default_env:` rather than from the application, and marks it
`Settings.implicit = true` — the only place that flag is ever set. `Configuration.load` mints every
explicit entry with it `false`, and YAML cannot reach it. When a single folder carries both, the
explicit entry is the one the application asked for. Ranking alone is not enough here: both keys
match at the path rank, and a plain lexicographic tiebreak picks an absolute path **every time**,
because `/` (0x2F) sorts below every letter and digit.

The flag replaced `isabspath(key)` as the signal. That proxy was exact only for the
`@import_models` route, which always passes an absolute folder; `set_models(mod, "db")`
implicit-loads under the relative string, so an explicitly loaded absolute key lost to it. The
key's spelling no longer matters.

**Unique, or ambiguous.** When the preference above still leaves more than one candidate, the
choice is genuinely arbitrary: we warn naming every candidate, then take the lexicographically
first so that at least the same configuration resolves the same way on every boot.

Folder-name matching is kept rather than removed because it is what makes the ordinary case work:
applications load configuration by short key (`Configuration.load("db")`, so `db_def_folder ==
"db"`) and import models by relative path (`@import_models "../db/models.jl"`, so the folder is
`"../db"`). Those agree on `abspath` only when `pwd()` lines up. `Configuration.load("db"; root =
APP_ROOT)` (#857) removes the dependency: the key stays `"db"` but `db_def_folder` is the absolute
folder, so the same import is an exact path hit from any working directory.

Free of globals and of `set_models` side effects — it only logs — so every rule is unit-testable
without loading a configuration, in the spirit of `_infer_self_heal_key`.

Deliberately not a raise: its callers decide. `set_models` turns `nothing` into the #1226 refusal,
and `_bind_if_loaded` (an `@models_module` `__init__`, which must not fail `using`) into "not yet".
"""
function _resolve_connect_key(path::AbstractString, config)
    target = _canonical_folder_path(path)
    tag = _folder_tag(path)
    tag_usable = _usable_folder_tag(tag)

    # Each candidate carries the entry's `implicit` flag (#553): the picker below never sees the
    # settings objects, and the flag travelling with the key is what stops the two disagreeing.
    by_path = Pair{String,Bool}[]
    by_name = Pair{String,Bool}[]
    for (k, v) in config
        folder = v.db_def_folder
        # `register_connection` entries carry no real folder, so every one of them would collide
        # with every other. `Configuration._resolve_loaded_key` skips them for the same reason; the
        # two resolvers should not disagree about what a folder is. Keyed on the flag, not the
        # folder string, which a static folder named `dynamic_connection` also holds (#623).
        v.dynamic && continue
        if _canonical_folder_path(folder) == target
            push!(by_path, k => v.implicit)
        elseif tag_usable && _folder_tag(folder) == tag
            push!(by_name, k => v.implicit)
        end
    end

    isempty(by_path) || return _pick_connect_key(by_path, path, "path")
    isempty(by_name) || return _pick_connect_key(by_name, path, "folder name")
    return nothing
end

# Choose among candidates that all matched at the same rank. Split out from `_resolve_connect_key`
# so the "explicit beats implicit" rule is testable on its own and cannot drift between ranks.
#
# Precondition: `candidates` is non-empty. Both call sites in `_resolve_connect_key` guard with
# `isempty`, and the `::String` return leaves nowhere to report an empty set, so this is an
# internal contract rather than a validated argument.
#
# Each candidate is `key => implicit`, the flag read off the settings entry by `_resolve_connect_key`
# (#553). A bare `Vector{String}` is a `MethodError` on purpose: the flag used to be inferred here
# from `isabspath(key)`, and a call site that still passes keys alone must not silently get that
# rule back.
function _pick_connect_key(candidates::Vector{Pair{String,Bool}}, path::AbstractString,
                           rank::String)::String
    length(candidates) == 1 && return first(only(candidates))

    # Narrow to the explicitly loaded keys FIRST, then break any remaining tie inside that set.
    # Doing it the other way round — preferring only when exactly one explicit key exists, and
    # otherwise sorting the whole list — puts the implicit keys back in the running, and an
    # absolute path sorts below every letter (`/` is 0x2F), so a single implicit key beat TWO
    # explicit ones.
    keys_all = first.(candidates)
    explicit = [k for (k, implicit) in candidates if !implicit]
    preferred = isempty(explicit) ? keys_all : explicit
    chosen = first(sort(preferred))

    # The prose is chosen by RANK, not by which branch we took. The two ranks describe opposite
    # situations and their remedies contradict each other: path-rank candidates are ONE folder
    # registered under several keys, where "give the folders distinct names" is impossible advice;
    # folder-name-rank candidates are SEVERAL different folders that happen to end in the same
    # component, where "remove the duplicate" sends the reader hunting for something that does not
    # exist. A rank-agnostic message is necessarily wrong at one of them.
    problem, remedy = rank == "path" ?
        ("this models folder is registered under more than one configuration key",
         "Load the folder once, before the models are registered, so only one entry exists.") :
        ("several configured folders share this folder's name",
         "Give the folders distinct final components, or load the intended connection before " *
         "registering the models.")

    # Orthogonal to the rank: did the explicit/implicit preference actually decide this?
    decided = length(preferred) < length(candidates) ?
        "Binding to the key your application loaded; the others are recorded as minted by " *
        "`set_models`' implicit load, so their environment came from `PORMG_ENV`/`default_env:` " *
        "rather than from your application. " :
        "Nothing distinguishes them, so the lexicographically first is used and the choice at " *
        "least stays the same on every boot. "

    # `candidates` is the FULL set, not the narrowed one: the entries the preference dropped are
    # exactly the implicit duplicates the reader has to go and remove, so hiding them leaves the
    # warning naming no actionable item.
    @warn("PormG: $problem, so the binding is ambiguous and queries may reach the wrong " *
          "database. " * decided * remedy,
          folder = path, rank = rank, candidates = sort(keys_all), chosen = chosen)
    return chosen
end

# The Revise reload hook (#1487). `PormGReviseExt` installs the real one through
# `Utils.set_revise_hooks!`; without Revise loaded it stays this no-op, so `source =` costs nothing in
# production. It lives here rather than in `Utils` because `set_models` calls it and `Models` is
# included first. The default used to duck-type `Main.Revise`, which was dead (the extension loads
# whenever Revise does) and broken: it called `Revise.add_callback` without the files it watches.
_noop_add_revise_callback(path::String, mod::Module, folder::String) = nothing

const _add_revise_callback_hook = Base.RefValue{Function}(_noop_add_revise_callback)

_add_revise_callback(path::String, mod::Module, folder::String) =
  _add_revise_callback_hook[](path, mod, folder)

#
# NOTE: keep this comment ABOVE the docstring. A comment between a docstring and the definition it
# documents silently detaches it — `@doc` binds to the next expression, and the comment is not one,
# so the string becomes a no-op and `?set_models` answers nothing. Nothing catches that: the package
# still precompiles, and `checkdocs = :public` only verifies that docstrings which EXIST reach the
# manual. It cost a debugging round in #295.
"""
    set_models(_module::Module, path::String; implicit = isinteractive(), source = nothing) -> nothing

Register every model `_module` declares (its `Models.@models …` line, #1602) against the database
configuration folder `path`, and resolve the relationships between them. A module that declares no
model set raises `ModelDefinitionError` naming the line to add: PormG does not scan a module's names
for models. `@import_models` and `@models_module` declare it for you. A package app calls it from its `__init__`, after loading
its configuration, on a models module it `include`d in the module body — the run-time bind, which
reads no `connection.yml` at precompile time (see `docs/src/configuration/setup.md`). In a REPL or a
script, `PormG.@import_models` (or `PormG.@models_module` for inline definitions) calls it for you.

`source` is the path of the file that defines `_module`. With Revise loaded, PormG registers a
reload for it: after an edit to that file, the next `Revise.revise()` (before every REPL command)
re-evaluates the module body into the same module and calls `set_models` again. Without Revise it
does nothing, so the same boot runs in production (#1487). `@import_models` passes it for you.

```julia
include("../db/models.jl")    # module body: defines `module models … end`, reads no configuration
function __init__()
    PormG.Configuration.load("db"; root = APP_ROOT, env = get(ENV, "RACECONTROL_ENV", "dev"))
    PormG.Models.set_models(models, "db"; source = joinpath(APP_ROOT, "db", "models.jl"))
end
```

Until a model is registered it is inert: it has no connection and no reverse relations. Building a
query still appears to work — `M.Driver.objects.filter(...)` returns a handler — but rendering or
executing it raises `InvalidConfigurationError`.

Registration does four things:

1. **Names the unnamed.** A model declared without a positional table name carries `name == ""`; it
   is filled in here from its declared binding, lowercased (`Race = Model(...)` → table `race`).
2. **Binds the connection.** `path` is matched against the loaded configurations to find the
   connection key, strongest match first and preferring an explicitly loaded key over one minted by
   the implicit load (`_resolve_connect_key`). A folder that matches **no loaded configuration
   raises `InvalidConfigurationError`** (#1226), naming the folder, the keys that are loaded and the
   `PormG.Configuration.load(…; root, env)` call to add before registering the models. PormG does
   not load the folder itself outside an interactive session (#1248): in a REPL (`isinteractive()`)
   it loads it, **with a warning**, guessing the environment (from `PORMG_ENV`, else
   `default_env:`) and the key (the caller's own path); a service, a test or a script gets that
   only per call, with `implicit = true`. Either way it raises `MissingConfigurationError` if
   `path` holds no `connection.yml`. See `docs/src/configuration/advanced.md`.
3. **Resolves relationships.** Each `ForeignKey`/`OneToOneField` target is resolved (a target given
   as a model-name `String` is replaced by the model object), `pk_field` defaults are applied, and
   the reverse accessor is installed on the target. An omitted `related_name` is derived and logged:
   the lowercase model name when it is the model's only relation to that target, `<model>_<field>`
   for every member of a group of two or more — counting `ForeignKey`, `OneToOneField` and
   `ManyToManyField` together (#396). A derived accessor is never written back onto the field. In
   every case the accessor is checked against the target's field names and its already-registered
   accessors; either clash raises `ModelDefinitionError`. `ManyToManyField`s get their join-table
   metadata built and cached.
4. **Rejects contradictions.** `on_delete = SET_NULL` on a `null = false` field, or `SET_DEFAULT`
   with no `default`, raises `ModelDefinitionError` here — at declaration, rather than later as a
   mangled `UPDATE`. **Every** such contradiction in the module is collected and reported in that
   one error, naming each offending model, field and fix, so a legacy schema carrying several of
   them is diagnosed in a single pass instead of one registration per field (#303). Only these two
   are aggregated: every *other* registration error — an unresolvable foreign-key or many-to-many
   target, a duplicate `related_name`, a model without exactly one primary key, an unusable
   explicit `through` model — raises the same type but still on the first occurrence, and preempts
   the aggregated report when present.

   Because the aggregated throw comes after every model is wired, a **swallowed** failure leaves a
   fully-wired, queryable graph. The `__init__` an `@models_module` block defines catches — though
   the first load of the macro still surfaces the error. The Revise reload
   catches too, and logs the error with a warning naming the models file. `delete()` keeps its own copy of both checks, and that is what still raises
   for a contradiction the caller never saw.

Calling it again is safe and is the supported way to pick up edits: reverse relations and
many-to-many caches are cleared before being rebuilt, so a reload cannot accumulate duplicates.

# Examples
```julia
module f1_models
import PormG.Models

Circuit::Models.ModelType = Models.Model(
  circuitid = Models.IDField(),
  name      = Models.CharField(max_length = 100),
)

Race::Models.ModelType = Models.Model(
  raceid    = Models.IDField(),
  year      = Models.IntegerField(),
  circuitid = Models.ForeignKey(Circuit, pk_field = "circuitid", on_delete = "CASCADE"),
)

Models.set_models(@__MODULE__, "db")   # tables `circuit` / `race`; Circuit gains a `race` accessor
end
```

with the configuration loaded first, e.g. `PormG.Configuration.load("db"; env = "dev")`.

Each model is bound with a typed global, `Race::Models.ModelType = …`, so `M.Race` is a typed read
rather than a dynamic one, and a reload is an ordinary assignment that reaches a running task too
(#1650, #1663). A module that binds its models with plain globals is accepted and registered the same
way, with one warning, once per session, naming the first plain binding (#1664). A `const` binding is
typed as well and is not warned about.

A connection with no folder — one built in code with `register_connection` — is bound by key
instead: `set_models(_module; key = "f1")` (#1606).

See also [`Model`](@ref), `PormG.@import_models`, `PormG.@models_module`.
"""
function set_models(_module::Module, path::String;
                    implicit::Bool = Configuration._is_interactive(),
                    source::Union{Nothing, String} = nothing)::Nothing
  @pormg_debug false
  # #550: ranked, unique-or-warn. This was a first-match `break` over `config`, which is a Dict —
  # so a folder-name match on an earlier-hashed key beat an exact path match on a later one.
  connect_key = _resolve_connect_key(path, config)

  # #1226: nothing matched, and the call did not opt in to the guess below — refuse, naming
  # the `load` call that is missing. Before, this always fell through to the implicit load; #550 and
  # #553 made it warn and rank, and it still connected to whichever environment it guessed. It comes
  # BEFORE the two records below: a refused call (a typo'd folder) must not register the module or
  # record its models folder (#1607), which the self-heal would then keep re-reading.
  isnothing(connect_key) && !implicit && throw(_unloaded_folder_error(path, config))

  @pormg_debug false
  if isnothing(connect_key)
    # Opted in (`implicit = true`, which a REPL gets by default — #1248), so this call is about to
    # GUESS two things at once:
    #
    #   1. the environment — `load` is called with no `env`, so `PORMG_ENV` wins when set and the
    #      file's `default_env:` otherwise (`Configuration._effective_env`).
    #      In a server that has not selected its env yet, that is usually `dev`, i.e. production.
    #   2. the key — the entry is registered under `path`, which callers pass as an ABSOLUTE path.
    #      A later `load("db"; env=...)` then creates a SECOND entry for the same folder, and which
    #      one a query uses depends on which the model happened to bind to. A safety check written
    #      against `config["db"]` is then inspecting an entry the queries never reach.
    #      The entry is marked `implicit = true` (#553): that flag, not the key's spelling, is what
    #      `_pick_connect_key` and `Configuration.load`'s migrate branch use to prefer the
    #      application's own entry over this one.
    #
    # The fix belongs at the call site: `Configuration.load(path; env = ...)` FIRST — and for a
    # precompiled package that call has to run at runtime (an `__init__`), because a module-body
    # call does not re-run when the image is loaded. See docs/src/configuration/advanced.md.
    @warn("PormG: no configured connection matches this models folder, so it is being loaded " *
          "implicitly — the environment is taken from `PORMG_ENV`/the file's `default_env:` and the entry is " *
          "keyed by this path. Load it explicitly before registering models to choose both.",
          folder = path)
    Configuration.load(path; implicit = true)
    # Re-resolve rather than assume `path` became the key: since #550 `Configuration.load` reuses
    # an entry already held under another spelling of this folder instead of adding a second one,
    # so the key it registered is not necessarily the string we handed it.
    connect_key = something(_resolve_connect_key(path, config), path)
  end

  # #1487: after the key is decided, so a refused call (above) watches nothing; before the models are
  # wired, so a `ModelDefinitionError` there (a bad foreign-key target) still leaves the file watched,
  # and saving the fix reloads it. Not while precompiling: a file watcher opened in the precompile
  # worker hangs it. The reload calls `set_models` without `source`, so it never re-registers itself.
  if source !== nothing && ccall(:jl_generating_output, Cint, ()) == 0
    _add_revise_callback(abspath(source), _module, path)
  end

  _register_models!(_module, path, connect_key)
  return nothing
end

"""
    set_models(_module::Module; key::String, source = nothing) -> nothing
    set_models(set::ModelSet; key::String, source = nothing) -> nothing

Register every model `_module` declares against the connection `key`, with no folder resolution
(#1606, proposal 1 of #1599). `key` is any registered connection — `Configuration.load`,
`register_connection` (a connection built in code, with no `connection.yml`), `register_offline` —
or one the connection resolver serves. An unknown key raises `InvalidConfigurationError` naming it;
nothing is loaded for you.

```julia
PormG.Configuration.register_connection("f1", "db/f1.sqlite"; adapter = "SQLite", env = "prod")
PormG.Models.set_models(models; key = "f1")
```

Everything else is what the folder form does: the model set is read (`Models.@models`), names are
filled, relations are resolved and checked, reverse accessors installed, and the key is recorded in
the module's model set, from which a restored image rebinds. It is the form for an application that
builds its configuration in code — a `juliac --trim` binary reads no YAML.

A trimmed binary passes the set itself, `set_models(models.MODEL_SET; key = "f1")`: its image keeps
only the module bindings its code references, so PormG cannot read `MODEL_SET` by name there. `source` registers the
Revise reload, as for the folder form. A connection from `register_connection` is read-only until its
write flags are set.
"""
set_models(_module::Module; key::String, source::Union{Nothing, String} = nothing)::Nothing =
  set_models(_require_model_set(_module); key = key, source = source)

function set_models(set::ModelSet; key::String, source::Union{Nothing, String} = nothing)::Nothing
  _module = set.mod
  Configuration._resolve_lazily!(key)
  haskey(config, key) || throw(InvalidConfigurationError(   # refusal-value-ok: a connection key, not a configured value
    "Cannot register the models in $(_module) under \"$(key)\": no connection is registered under " *
    "that key. Register it first — `PormG.Configuration.register_connection($(repr(key)), …)` or " *
    "`PormG.Configuration.load($(repr(key)); env = \"…\")` — PormG does not load it for you."))
  if source !== nothing && ccall(:jl_generating_output, Cint, ()) == 0
    _add_revise_callback(abspath(source), _module, key)
  end
  _register_models!(set, nothing, key)
  return nothing
end

# Register `mod` again from what its registration recorded: by key when it was registered by key
# (#1606), else by folder. The self-heal (2a) and the Revise reload use it, so a key-bound module is
# never re-resolved through a folder it does not have.
function _register_again!(mod::Module, path::AbstractString)::Nothing
  record = _model_set(mod)
  # Registered by folder: re-resolve that folder (the record's; `path` is the caller's copy of it).
  record !== nothing && record.folder !== nothing &&
    return set_models(mod, record.folder::String; implicit = false)
  if record !== nothing && record.key !== nothing
    haskey(config, record.key) ||
      throw(InvalidConfigurationError(
        "The models in $(mod) were registered under the connection \"$(record.key)\", which is not " *
        "registered in this session. Register it before the first query; PormG does not bind them " *
        "to another connection in its place."))
    _register_models!(mod, nothing, record.key::String)
    return nothing
  end
  # No record to go by: `path` is what `REGISTERED_MODULES` holds, the connection key. Bind by it when
  # it is registered; resolve it as a folder only as the last resort.
  haskey(config, path) && return _register_models!(mod, nothing, String(path))
  set_models(mod, String(path); implicit = false)
  return nothing
end

# #1664: the model bindings `set_models` has already reported as plain globals, keyed by the module
# that OWNS the binding (an imported model is reported under its owner, where the fix belongs).
# Process-wide, so a second registration of the same module — a reload, the self-heal — is silent
# under any logger, including the fresh `TestLogger` every `@test_logs` block installs.
const _REPORTED_PLAIN_BINDINGS = Set{Tuple{Module, Symbol}}()
const _REPORTED_PLAIN_BINDINGS_LOCK = ReentrantLock()

# #1664: warn when a model binding has no type the compiler can know. Such a binding works, but every
# `M.Race` read is untyped: a dynamic call under the JIT, an error under `juliac --trim`. The warning
# suggests the form PormG writes and documents, the typed global `Race::Models.ModelType = …`
# (#1663, #1672), and says a `const` binding is accepted too: both are typed, so neither is warned
# about. The check runs here, at registration, never on the query path.
#
# Cadence: one `@warn` per registration that finds bindings not reported before, naming the first
# (in declaration order, #1602) and counting the rest, with `maxlog = 1`, so the console shows it once per
# session however many models modules a process registers (the unit suite registers hundreds). The
# seen set above is what keeps a re-registration silent under a logger whose `maxlog` count is fresh.
#
# `Core.get_binding_type` is not public in Julia 1.13 (`test_plain_model_binding_warning.jl` pins
# it); it returns the declared type of a typed global and `Any` for a plain or `const` one. Both it and
# `isconst` are asked of `_module`, the module that has the name: there they follow an import, renamed
# or chained, to the owner's binding. Asked of the owner under the importer's name, they read a binding
# that a renamed import (`import .Owner: Circuit as Track`) does not have, and a `const` model was
# reported as the plain global `Owner.Track` (#1671). The report names the owner's own binding
# (`_owner_binding_name`), the line to fix. Skipped while generating output: the SQLite
# extension's precompile workload registers plain models on purpose, and a package's models are
# registered again at run time (`_bind_if_loaded`, `_rebind_from_record`), where the author sees it.
function _warn_plain_model_bindings(_module::Module, models::Vector{ModelType},
                                    bindings::IdDict{ModelType, Symbol})::Nothing
  ccall(:jl_generating_output, Cint, ()) == 0 || return nothing
  plain = Tuple{Module, Symbol}[]
  @lock _REPORTED_PLAIN_BINDINGS_LOCK begin
    for model in models
      binding = bindings[model]
      # A binding not there to judge (a `using`-scoped model reached by its owner's name, a trimmed
      # image that dropped it) is not reported: the warning is about a binding's declared type.
      isdefinedglobal(_module, binding) || continue
      isconst(_module, binding) && continue
      Core.get_binding_type(_module, binding) === Any || continue
      owner = something(_binding_owner_or_nothing(_module, binding), _module)
      owner_name = owner === _module ? binding : _owner_binding_name(owner, binding, model)
      entry = owner_name === nothing ? (_module, binding) : (owner, owner_name)
      (entry in _REPORTED_PLAIN_BINDINGS || entry in plain) && continue
      push!(plain, entry)
    end
    union!(_REPORTED_PLAIN_BINDINGS, plain)
  end
  isempty(plain) && return nothing
  owner, binding = plain[1]
  more = length(plain) - 1
  rest = more == 0 ? "" : more == 1 ? " 1 more model binding registered here is plain too." :
         " $(more) more model bindings registered here are plain too."
  @warn("PormG: `$(owner).$(binding)` is a plain global, so every `$(owner).$(binding)` read is " *
        "untyped (a dynamic call under the JIT, an error under `juliac --trim`); bind it with " *
        "`$(binding)::Models.ModelType = Models.Model(…)` (a `const` binding is accepted too).$(rest) " *
        "This warning is shown once per session. See " *
        "`upgrade_guide(from = v\"0.9\")` → \"The generated models file binds each model with a " *
        "typed global (`Race::Models.ModelType = …`); a plain or `const` file still loads (#1650)\".",
        maxlog = 1)
  return nothing
end

# The half of `set_models` after the key is decided: record the module, then bind and wire every
# model in it to `connect_key`. Split out (#1227) so `ensure_model_initialized` can rebind a module
# to the key its `ModelSet` recorded (#1607) without resolving the folder again — resolving is a scan
# of `config`, and that is the step a restored image must not repeat.
_register_models!(_module::Module, path::Union{Nothing, String}, connect_key::String)::Nothing =
  _register_models!(_require_model_set(_module), path, connect_key)

function _register_models!(record::ModelSet, path::Union{Nothing, String}, connect_key::String)::Nothing
  _module = record.mod
  # #343: one walk yields the models AND their Julia bindings. The binding cannot be recovered later
  # from a model — `name` is validated lowercase (#300) — so it is captured here or it is lost.
  models, bindings = _collect_models_and_bindings(record)
  _warn_plain_model_bindings(_module, models, bindings)

  # Register for lazy loading / self-healing: the folder, or the key for a key-registered module. The
  # set is kept by module too (#1606): a trimmed image cannot read `MODEL_SET` by name.
  REGISTERED_MODULES[_module] = connect_key
  REGISTERED_SETS[_module] = record

  settings::PormGSettings = Configuration.get_settings(connect_key)

  # #1607: the registration record is the module's own `ModelSet` (its body created it, so it exists
  # before the module closed), mutated here — nothing is evaluated into the module. A package image
  # saves it with the module, which is what lets a restored image rebind (#1227):
  #   * `folder` — the models folder, for the self-heal's re-registration (`nothing` for a module
  #     registered by key, #1606, which is re-registered by its key);
  #   * `key` / `load_root` — the KEY the application loaded the folder under and the root it loaded it
  #     relative to (#857). A restored image rebinds from them by key, never by scanning `config`,
  #     and the refusal it raises names the exact `load(key; root, env)` call to add. Not recorded for
  #     an implicit entry, whose key is a guessed absolute path.
  # It replaced two `invokelatest(Core.eval, …)` constant writes (`__pormg_init_path__`,
  # `__pormg_binding__`) into the closed module, which a trimmed binary cannot run: there `Core.eval`
  # raised `UndefVarError`, a catch-all swallowed it, and boot reported success (#1599 round 3).
  record.folder = path
  if !settings.implicit
    record.key = connect_key
    record.load_root = _binding_root(connect_key, settings.db_def_folder)
  end

  # set the original module in models and clear related objects for idempotency
  for model in models
    model._module = _module
    empty!(model.related_objects)
    model.cache.many_to_many = Dict{String, ManyToManyRelation}()
  end
  # #303: self-contradicting field declarations are ACCUMULATED across every model and every
  # field, then raised once below. See `_render_contradictions` for the ordering contract.
  contradictions = ModelContradiction[]

  # #396: reverse-accessor wiring. Every relation a model declares to a given target is counted
  # BEFORE any of them registers, so a derived accessor cannot depend on the order
  # `pairs(model.fields)` happens to walk in. `_derived_reverse_accessor` carries the rule and why
  # it is symmetric; `_register_reverse_accessor!` carries the guards.
  for model in models
    model.connect_key = connect_key
    # Hoisted: both describe the CHILD (`model`) and are identical for every relation it declares.
    # The logical name was recomputed per field before #343, inconsistently — sometimes inline,
    # sometimes into a local of the same name.
    model_name = get_model_name(model, settings)::Symbol
    model_binding = bindings[model]
    # #65: single-sourced FK/O2O resolution + pk_field defaulting, shared with the migration prelude
    # via `resolve_fk_target!`, with `strict=true` throwing on an unresolvable target. Since #396 it
    # runs inside the pre-scan rather than mid-walk, so it fires before this model wires ANY of its
    # relations instead of after however many happened to precede it in hash order. That is a state
    # a successful run also produces, so nothing observable changed.
    #
    # The throw stays IMMEDIATE and out of #303's collector, permanently. Structurally, the resolved
    # target drives every line of wiring below, so collecting would mean strict=false plus a
    # `continue` that silently skips it — and it would change how the runtime path uses a helper
    # SHARED with the migration prelude (`planner.jl` calls it strict=false). Semantically, a missing
    # referent is not a contradiction between two settings on one field: the model graph cannot be
    # built at all, so walking on produces cascading noise, not more signal.
    targets, counts = _collect_relation_targets(model, record)

    for (field_name, field) in pairs(model.fields)
      if field isa sRelationalColumn
        field_to = targets[field_name]
        accessor = _reverse_accessor_for(model, model_name, field_name, field, field_to, counts)
        _register_reverse_accessor!(field_to, accessor, model, model_name, model_binding,
                                    field_name, field)

        # check on_delete — a schema that contradicts itself is rejected at registration (#287).
        # These were `@error` logs until #287: they named the problem and then let the broken model
        # through, so the contradiction resurfaced later as a mangled UPDATE or a database-level
        # constraint violation. The delete collector keeps its own copies of both guards for models
        # that never pass through `set_models`; this is the layer that catches them at declaration.
        #
        # #303 COLLECTS instead of throwing, so ONE run reports every contradiction in the module.
        # Nothing after this line depends on the result — the reverse-relation wiring above is
        # already done — so a field that fails here still leaves the model graph in exactly the
        # state a clean run would produce.
        _collect_field_contradictions!(contradictions, model, field_name, field)
        _collect_unmanaged_target_contradiction!(contradictions, model, field_name, field, field_to)

      elseif field isa sManyToManyField   # narrows the field union (#1604)
        # #396: the accessor is computed HERE, from the group, and threaded in — never re-derived
        # inside the registrar. `_m2m_query` filters on `relation.inverse_accessor`, so the slot the
        # manager reads and the key that lands in `related_objects` have to be the same string.
        related_model = targets[field_name]
        accessor = _reverse_accessor_for(model, model_name, field_name, field, related_model, counts)
        _register_many_to_many_relation!(_module, settings, model, field_name, field;
                                         related_model = related_model, reverse_accessor = accessor)
      end
    end
  end

  # Registration FAILS — informatively, not downgraded to a warning (#303). Deferring the throw to
  # here means every model is wired before it fires, which is strictly more wiring than the
  # pre-#303 mid-loop abort did. That is safe: the wiring performed is exactly what a SUCCESSFUL
  # run performs (no half-state a success would not also produce), and every `set_models` call
  # `empty!`s `related_objects` and drops the many-to-many cache before rebuilding (see the loop
  # above), so a re-run cannot accumulate.
  #
  # One consequence worth knowing, because it is uniform now rather than order-dependent: every
  # model comes out of a run that fails HERE with a valid `connect_key`, so
  # `ensure_model_initialized`'s fast path reports it initialized. Pre-#303 that depended on whether
  # the model happened to be walked before the throwing one — i.e. on Dict/`names` order. (A run
  # that fails at one of the earlier in-loop throws still leaves the models after it unbound.)
  # So a caller that swallows this throw — the `__init__` an `@models_module` block defines, or the
  # Revise reload callback — is left with a fully-wired, queryable graph
  # rather than a partly-wired one, and `deletion.jl`'s own copies of these two guards are what
  # still catch the contradiction at delete time.
  for model in models, (field_name, field) in pairs(model.fields)   # #2081: after every target is resolved
    field isa sRelationalColumn && _collect_key_chain_contradiction!(contradictions, model, field_name, field)
  end
  isempty(contradictions) ||
    throw(ModelDefinitionError(_render_contradictions(contradictions, _module)))

  return nothing
end

"""
    connection_key(model) -> Union{String, Nothing}

The connection key `model` is bound to — the configuration its queries run against — or `nothing`
while it is not bound yet (#1229). The public way to ask what the `connect_key` field holds:

```julia
PormG.Models.connection_key(M.Driver)   # "db"
```

It reads the binding as it stands and does not trigger the self-heal; a model that has not been
queried yet in a restored session can still report its import-time key while that key is unloaded.
"""
connection_key(model::PormGModel)::Union{String, Nothing} = model.connect_key

"""
    bind!(model, key::String) -> model

Bind one model to the loaded connection `key`, and do nothing else (#1230): the narrow half of
`set_models`, for a model built at runtime — a library's own infrastructure table, say — that is not
part of a models module. It sets the connection the model's queries use and returns the model.

```julia
LiveTiming::PormG.Models.ModelType = PormG.Models.Model("live_timing", id = PormG.Models.IDField(),
                                      payload = PormG.Models.TextField())
PormG.Models.bind!(LiveTiming, "db")
PormG.Migrations.ensure_table!(LiveTiming, "db")
```

`key` is accepted when it names a configuration that is registered — by `load`, `register_connection`
or `register_offline` — or one the connection resolver (`Configuration.set_connection_resolver`)
serves: such a key is resolved here as `get_settings(key)` would resolve it, so no prior call is
needed (#1255). Any other key raises `InvalidConfigurationError` naming the `load` call, and no
folder is loaded for you (#1226). Unlike `set_models`, it does not register a module, record a
binding, name the model, resolve `ForeignKey` targets given by name or install reverse accessors — a
model that relates to others belongs in a models module registered with `@import_models`.
"""
function bind!(model::PormGModel, key::String)
  Configuration._resolve_lazily!(key)
  resolver = Configuration._CONNECTION_RESOLVER[] === nothing ? "" :
    " The connection resolver did not resolve it either."
  haskey(config, key) || throw(InvalidConfigurationError(   # refusal-value-ok: a connection key, not a configured value
    "Cannot bind the model \"$(model.name)\" to \"$(key)\": no configuration is loaded under that " *
    "key.$(resolver) Load it first — `PormG.Configuration.load($(repr(key)); env = \"…\")` — PormG " *
    "does not load it for you."))
  isempty(model.name) && throw(InvalidConfigurationError(
    "Cannot bind a model with no table name: give `Models.Model` the name as its first argument " *
    "(`Model(\"live_timing\", …)`), or register it through a models module."))
  model.connect_key = key
  return model
end

# #1227: the root a key was loaded relative to — `load(key; root)` stores the folder as the canonical
# `joinpath(root, key)` — or `nothing` when it was not (`load("db")` keeps the folder relative; an
# absolute key has no root). Read off the stored folder so the binding needs no new `Settings` slot.
function _binding_root(key::AbstractString, folder::AbstractString)::Union{Nothing, String}
  (isabspath(key) || !isabspath(folder)) && return nothing
  key_parts, folder_parts = splitpath(normpath(key)), splitpath(folder)
  n = length(key_parts)
  (n < length(folder_parts) && folder_parts[end-n+1:end] == key_parts) || return nothing
  return joinpath(folder_parts[1:end-n])
end

# #1227: rebind `mod` from the key its registration recorded (#1607: in its `ModelSet`). `false` when
# it recorded none (never registered, or only through an implicit load), so the caller falls back to
# the older cases. Otherwise it binds to the recorded key when that key is loaded, and raises
# `InvalidConfigurationError` when it is not — naming the key and the `load` call. It never scans
# `config` for another key and never loads: which configuration the models use was decided by the
# application at import time, and a restored image repeats that decision rather than re-deriving it.
function _rebind_from_record(mod::Module)::Bool
  record = _model_set(mod)
  (record === nothing || record.key === nothing) && return false
  (; key, load_root, folder) = record
  root = load_root
  key::String
  # #1606: a key the module was registered by (`folder === nothing`) may be a `register_connection`
  # entry: rebinding is by key, so no folder is resolved and a dynamic entry is accepted. A module
  # registered by folder keeps the old rule: a dynamic entry holds no folder to match.
  if haskey(config, key) && (folder === nothing || !config[key].dynamic)
    _register_models!(mod, folder, key)
    return true
  end
  root_kw = root === nothing ? "" : "root = $(repr(root)), "
  throw(InvalidConfigurationError(   # refusal-value-ok: a connection key, not a configured value
    "The models in $(mod) were bound to the configuration \"$(key)\" when they were imported, and " *
    "\"$(key)\" is not loaded in this session. Load it before the first query — " *
    "`PormG.Configuration.load($(repr(key)); $(root_kw)env = \"…\")`, in a package from `__init__`. " *
    "PormG does not bind them to another configuration in its place."))
end

# #1226: the refusal `set_models` raises for a models folder no `Configuration.load` has loaded. It
# names what is loaded, because the usual cause is a key loaded under another folder (a typo, or a
# `root` that resolves elsewhere), and the call to add, spelled for the folder at hand so it pastes
# back: `root` is the folder's parent and the key its last component, as `load(…; root)` expects.
function _unloaded_folder_error(path::AbstractString, config)::InvalidConfigurationError
  static = sort!([k for (k, v) in config if !v.dynamic])
  loaded = isempty(static) ? "none" : join(("\"" * k * "\"" for k in static), ", ")
  folder = _canonical_folder_path(path)
  hint = "PormG.Configuration.load($(repr(basename(folder))); root = $(repr(dirname(folder))), env = \"…\")"   # refusal-value-ok: the models folder, a path
  return InvalidConfigurationError(
    "No loaded configuration matches the models folder \"$(path)\", so its models cannot be bound to " *
    "a connection. PormG does not load it for you: that load would choose the environment " *
    "(`PORMG_ENV`, else the file's `default_env:`) and the key on your behalf. Configurations " *
    "loaded now: $(loaded). Load it before registering the models — `$(hint)` before " *
    "`@import_models` — and, in a package, again from `__init__`. To load it implicitly anyway, " *
    "with a warning, pass `implicit = true` to `Models.set_models`; a REPL does that by default.")
end

# #1607: `@models_module` records its folder from the module body, before registering.
function _record_folder!(mod::Module, folder::AbstractString)::Nothing
  (_model_set(mod)::ModelSet).folder = String(folder)
  return nothing
end

# The `@models_module` `__init__` form: the folder from the module's record.
function _bind_if_loaded(mod::Module)::Nothing
  record = _model_set(mod)
  record === nothing && return nothing
  record.folder === nothing && record.key === nothing && return nothing
  return _bind_if_loaded(mod, something(record.folder, record.key)::String)
end

# #1226: bind `mod` to `path` only when a configuration matching `path` is loaded. Otherwise do
# nothing — never the implicit load, not even in a REPL (#1248): `using SomePackage` at a REPL is an
# interactive session too, and a package's `__init__` loading a folder for it is the guess #1226
# removed. This is what the `__init__`
# that `@import_models` and `@models_module` inject call: `@models_module`'s runs when a package
# image is restored, BEFORE the parent package's own `__init__` has loaded anything, so refusing
# there would fail `using` for the documented body-plus-`__init__` bootstrap. Skipping leaves the
# module to `ensure_model_initialized`, which raises the refusal on the first `.objects` if the
# folder is still not loaded then.
function _bind_if_loaded(mod::Module, path::AbstractString)::Nothing
  # #1227: a module that recorded its binding binds to that KEY or not at all — the same rule as the
  # self-heal. `@models_module`'s `__init__` runs when an image is restored, so resolving the folder
  # here would bind it to whichever key happens to hold the folder in this session.
  record = _model_set(mod)
  if record !== nothing && record.key !== nothing
    (; key, folder) = record
    if haskey(config, key) && (folder === nothing || !config[key].dynamic)   # #1606, as above
      _register_models!(mod, folder, key::String)
    end
    return nothing
  end
  if _resolve_connect_key(path, config) !== nothing
    set_models(mod, String(path); implicit = false)
  end
  return nothing
end

"""
    _infer_self_heal_key(model::PormGModel, models_in_mod, config) -> String | Nothing

Decide which connection key to self-heal `model` to by inference, or `nothing` when the
choice would be ambiguous. SAFE-BY-DEFAULT: with more than one connection configured we
refuse to guess — a wrong guess silently routes queries to the wrong database (e.g. binding
`db`-models to `db_reporting`). We infer a key only when there is exactly one connection AND
`model` is actually one of the models defined in its module (`models_in_mod`).

A lone `register_connection` entry is refused too (#683). The caller re-registers through
`set_models(mod, config[key].db_def_folder)`, and a dynamic entry's folder is only the label
`"dynamic_connection"`: the resolvers skip dynamic entries, so that call would fall through to
loading `./dynamic_connection/connection.yml` from the working directory.

Pure by construction (no globals, no `set_models` side effects), so the "≥2 connections ⇒
refuse" invariant is unit-testable in isolation. Callers pass `get_all_models(mod)` as
`models_in_mod` and the global `config`.
"""
function _infer_self_heal_key(model::PormGModel, models_in_mod, config)
    length(config) == 1 || return nothing                     # >1 connection → never guess
    any(m === model for m in models_in_mod) || return nothing # model not defined in this module
    key = first(keys(config))
    config[key].dynamic && return nothing                     # no folder to re-register from (#683)
    return key
end

# #1250: the negative result of the self-heal scan, per model, for a model that is bound to nothing
# and belongs to no module — one built with a bare `Models.Model(...)` and never passed to
# `set_models` or `bind!`. `.objects` calls `ensure_model_initialized` on every access, so such a
# model used to repeat cases 2a and 2c (every registered module's models, then every loaded module
# carrying the marker) on every query, only to return `false` again: about a millisecond a query with
# fifty models in one marked module.
#
# For such a model the scan reads two collections — `REGISTERED_MODULES` (2a) and
# `Base.loaded_modules` (2c); case 1 needs a `connect_key` and 2b a `_module` — so the cache
# stores their sizes, `_unbound_scan_signature`, and skips the scan while they are the ones recorded
# with the last "not found".
#
# Where it lives. The model's own `cache.unbound_scan` slot, so it goes away with the model, as the
# `WeakKeyDict` it replaced let it (#1599, layer 3): that dictionary's `WeakRef` keys hashed and compared
# the model as `Any`, and it registered a finalizer per entry, three calls a `juliac --trim` build cannot
# compile.
#
# Thread safety. Reads and writes of the slot take `_UNBOUND_SCAN_LOCK`, as the `WeakKeyDict`'s were
# serialized under its own lock, so concurrent `.objects` calls never see a torn entry. The
# signature is taken BEFORE the scan and recorded only when the scan found nothing, so it describes
# what the scan read: a registration racing with the scan changes a size and the next call scans
# again, at the cost of one more scan, never a stale "not found". Binding the model — `set_models`,
# `bind!`, an assignment to `connect_key` — takes it out of the cached case and onto the fast path.
# What the sizes cannot see is a module replaced by another of the same count, or a model `eval`ed
# into an already-registered module afterwards; either still has to go through `set_models`, which
# binds it.
#
# A model with a `connect_key` or a `_module` is never cached: case 1 reads `config`, and a
# registered model's misses go through #1227's rebind and #1226's refusal, which raise rather than
# return `false`.
const _UNBOUND_SCAN_LOCK = ReentrantLock()

_unbound_scan_recorded(model::ModelType)::Union{Nothing, Tuple{Int, Int}} =
  @lock _UNBOUND_SCAN_LOCK model.cache.unbound_scan

function _record_unbound_scan!(model::ModelType, signature::Tuple{Int, Int})::Nothing
  @lock _UNBOUND_SCAN_LOCK model.cache.unbound_scan = signature
  return nothing
end

_unbound_scan_signature()::Tuple{Int, Int} = (length(REGISTERED_MODULES), length(Base.loaded_modules))

"""
    ensure_model_initialized(model::PormGModel)

Checks if a model has been initialized (i.e., has a connect_key that exists in `config`).
If not, and its module recorded the key it was bound to at import (its `ModelSet`, #1227, #1607), it
rebinds to that key when it is loaded and raises `InvalidConfigurationError` naming the
`load(key; root, env)` call when it is not — without looking for another key. A module with no
record (registered before #1227) is self-healed by:
1. Remapping stale path-based keys to current session alias keys
2. Re-registering via REGISTERED_MODULES
3. Scanning loaded modules for a recorded models folder
4. Using the model's own `_module` reference (survives precompilation)

It only ever binds to a configuration that is already loaded — never the implicit load, not even in
a REPL (#1248). When the model's own models folder is not loaded, it raises the
`InvalidConfigurationError` `set_models` gives (#1226).
"""
function ensure_model_initialized(model::PormGModel)
    # Fast path: already properly initialized
    if !isnothing(model.connect_key) && haskey(config, model.connect_key)
        return true
    end

    # #1250: a model with no module that the last scan did not find, with nothing it reads changed
    # since, is not found again — see `_UNBOUND_SCAN_LOCK`.
    signature = isnothing(model._module) && isnothing(model.connect_key) ?
        _unbound_scan_signature() : nothing
    if signature !== nothing && _unbound_scan_recorded(model) == signature
        return false
    end

    # #1227: the module recorded the key it was bound to at import — rebind to it, or refuse. This
    # comes before every case below, which all re-derive a key: case 1 and the inference by scanning
    # `config`, 2a–2c by resolving a folder again.
    if !isnothing(model._module) && _rebind_from_record(model._module)
        return true
    end

    # Case 1: Key exists but is not in config (likely a path mismatch after precompilation)
    if !isnothing(model.connect_key) && !haskey(config, model.connect_key)
        # #550: the same ranked resolver as `set_models`. This was its own first-match loop over
        # `config`, with the identical hash-order defect — and case 2b below already states the
        # rule both of them broke ("We must NOT guess by scanning `config`").
        k = _resolve_connect_key(model.connect_key, config)
        if !isnothing(k)
            # @warn, not @info: this fires when a model's key is absent from `config` entirely. It
            # is a recovery, not a normal event, and what it recovers from is usually a
            # configuration that was never loaded for the session.
            @warn("PormG: remapping model connect_key — its key is not in the configuration. " *
                  "Load the folder before the models are registered to bind deterministically.",
                  model = model.name, from = model.connect_key, to = k)
            model.connect_key = k
            return true
        end
    end

    # Case 2: Uninitialized or lost registration
    @pormg_debug false
    
    # 2a. Check explicitly registered modules
    for (mod, path) in REGISTERED_MODULES
        models_in_mod = get_all_models(mod)
        for m in models_in_mod
            if m === model
                @info "Self-healing: Initializing model $(model.name) from registered module $(mod)"
                _register_again!(mod, path)    # #1606: by key when registered by key
                return true
            end
        end
    end

    # 2b. If the model has _module set (survives precompilation), re-register it from the
    #     module's OWN recorded models folder (its `ModelSet`, #1607; recorded by every
    #     @import_models/@models_module). That path is authoritative — it binds the module
    #     to the connection it was actually defined for. We must NOT guess by scanning
    #     `config`: in a multi-connection setup the first entry iterated could be the wrong
    #     database, silently routing queries there (e.g. binding `db`-models to `db_reporting`).
    #
    #     #1226: it rebinds to a LOADED configuration or refuses — it never loads one. `set_models`
    #     raises `InvalidConfigurationError` for a folder nothing loaded; that is recorded rather
    #     than swallowed, and raised below if no other case binds the model. Returning `false` let
    #     `.objects` carry on to a vaguer "pool does not exist" error at render time.
    refusal = nothing
    if !isnothing(model._module)
        mod = model._module
        record = _model_set(mod)
        if record !== nothing && record.folder !== nothing
            try
                set_models(mod, record.folder::String; implicit = false)
                if !isnothing(model.connect_key) && haskey(config, model.connect_key)
                    @info "Self-healing: Re-registered $(model.name) from module $(mod) source path"
                    return true
                end
            catch e
                e isa InvalidConfigurationError && (refusal = e)
            end
        end
        # Fallback: infer the key from `config`, but only when unambiguous. The decision
        # (refuse to guess with >1 connection) lives in `_infer_self_heal_key` so it can be
        # tested in isolation; here we just act on its verdict. Not after a refusal (#1226): the
        # module recorded its own folder above, and binding it to the one other folder that happens
        # to be loaded is the guess the refusal exists to stop.
        if isnothing(model.connect_key) && refusal === nothing
            try
                inferred = _infer_self_heal_key(model, get_all_models(mod), config)
                if inferred !== nothing
                    set_models(mod, config[inferred].db_def_folder; implicit = false)
                    if !isnothing(model.connect_key) && haskey(config, model.connect_key)
                        return true
                    end
                end
            catch
                # swallows any error: the inferred key is a best-effort fallback; when it
                # fails, the cases below bind the module or raise their own refusal.
            end
        end
    end

    # 2c. Scan loaded packages for a recorded models folder (their `ModelSet`, #1607).
    #     Only the module that defines `model` is registered: this used to run `set_models` on every
    #     marked module it met and check membership afterwards, which bound unrelated modules —
    #     and, since #1226, would raise a refusal that is not about this model.
    for (pkgid, mod) in Base.loaded_modules
        record = _model_set(mod)
        if record !== nothing && record.folder !== nothing && any(m === model for m in get_all_models(mod))
            _rebind_from_record(mod) && return true     # #1227, as above
            path = record.folder::String
            @info "Self-healing: Recovered registration for $(mod) from its recorded models folder"
            try
                set_models(mod, path; implicit = false)
            catch e
                e isa InvalidConfigurationError && (refusal = e)
                continue
            end
            return true
        end
    end

    refusal === nothing || throw(refusal)
    signature === nothing || _record_unbound_scan!(model, signature)
    return false
end

# Validate a field-name REFERENCE and return it verbatim. The declared case is PRESERVED (#57): a
# field declared `driverId` keeps that case as its identity and its column name, so PormG can
# faithfully target mixed-case/uppercase DB columns. Table/model names still lowercase — see
# `format_model_name` below.
#
# It used to strip ONE leading underscore, the escape hatch that let a column whose name is a Julia
# keyword be declared as a kwarg (`_end = CharField()` -> column `end`). #317 retired that: `db_column`
# (#50) states the same thing explicitly, and the strip had already cost two bugs (#306, and the
# `Model_to_str` output that would not reload, patched in #316).
#
# This function is now a pure pass-through validator, and the rejection of a leading underscore
# deliberately does NOT live here. Every caller other than the declaration paths is a REFERENCE to an
# existing field key — `pk_field` (`src/models/fields.jl`), `UniqueConstraint` fields,
# ManyToMany `source_field`/`target_field`, and `_normalize_row_symbol` on the row-read path
# (`src/querybuilder/types.jl`). A model built from a `Dict` (the `inspectdb` / Django-importer paths)
# may legitimately be keyed `_id`, and every one of those references must resolve to it. Throwing here
# would also surface a `ModelDefinitionError` out of `row._id`, which is a read, not a definition.
# The declaration guard is `_validate_declared_field_name` below.
#
# `__` and `@` are still rejected: `__` is the lookup separator (`driverid__surname`) and `@` the
# operator marker, so a field spelled with either is unqueryable regardless of the hatch.
# #603: `AbstractString` — `pk_field`, `source_field` and `target_field` all route a user-supplied
# name through here, and every one of those slots is `String`-typed on the field struct. The return
# annotation forces the conversion, so callers keep getting a concrete `String`.
function format_fild_name(name::AbstractString)::String
  isempty(name) && return String(name)
  if occursin(r"__|@", name)
    throw(ModelDefinitionError("The field name $name contains __ or @; this is not allowed"))
  end
  return String(name)
end
function format_fild_name(name::Nothing)::Nothing
  return nothing
end
format_fild_name(name::Symbol)::String = name |> String |> format_fild_name

# Table/model names are LOWERCASED (frozen schema convention, #33) — independent of field-name case
# preservation (#57). A pure fold, nothing more.
#
# It used to be `lowercase ∘ format_fild_name`, inheriting the leading-underscore strip — which is
# exactly what split #306: `Model("_order", …)` created table `_order` while a `ForeignKey` targeting
# it rendered `REFERENCES "order"`. With the strip gone (#317) both sides render `_order` and the
# split is unreachable. It also carries NO validation: every caller runs at render/compare time on a
# name that may have been read out of a live database (`fk_target_table` for an unresolved String
# target, the model-reference comparisons, the ManyToMany table/accessor derivations, and the two
# `get_all_models` implementations that fill a blank name from the Julia binding). Shape policy lives
# at declaration time, in `_validate_positional_model_name` below.
function format_model_name(name::String)::String
  return lowercase(name)
end
function format_model_name(name::Symbol)::String
  return name |> String |> format_model_name  
end
function format_model_name(name::PormGModel)::String
  return name.name |> format_model_name
end

# A POSITIONAL model name must already be lowercase (#300) and must not start with '_' (#306). It is
# the one identifier in a `Model(...)` call that nothing normalizes: the two callers that FILL
# `ModelType.name` run it through `format_model_name` but guard on `attr.name == ""`, so they only
# ever reach a binding-derived name (`src/Models.jl` `get_all_models`, `src/migrations/planner.jl`
# `get_all_models`), which `format_model_name` lowercases as it fills it. Field names get their own
# declaration-time gate, `_validate_declared_field_name` below.
#
# Left unchecked, a mixed-case name SPLITS the schema — `makemigrations` lowercases it into the DDL
# while the query builder quotes it as declared — so the model migrates one table and then queries
# another: silent on SQLite, fatal on PostgreSQL (#300).
#
# A LEADING UNDERSCORE is rejected too (#306), now on its own footing. It was originally rejected
# because it split the schema the same way: `format_model_name` stripped one underscore when rendering
# an FK `REFERENCES` target while `create_table` wrote the stored name verbatim, so `Model("_order", …)`
# created `_order` and referenced `order`. #317 retired that strip, so both sides now render `_order`
# and THAT split is unreachable. The rejection stands as policy, not as a bug guard: a PormG model name
# is a lowercase LOGICAL identifier, and a leading underscore is not a shape PormG generates — exactly
# the same reasoning as the case rule above. A physical table that does have one is named with
# `db_table` (#59), which carries it verbatim.
#
# Scope: this checks CASE and a LEADING UNDERSCORE only. It is NOT `format_model_name`, which is now a
# pure `lowercase` fold applied to STORED names at render time, and it applies no other
# identifier-shape validation — a reserved word or a name with a space still renders invalid bare DDL.
#
# Reject rather than fold, in both cases — even now that `db_table` (#59) exists as the escape valve.
# Folding here would still discard a stated intent silently; `db_table` is how that intent gets
# expressed instead: `Model("driver_races", db_table = "Driver_Races", …)`.
#
# `hint` is computed underscore-aware, and stripping is `lstrip(…, '_')` (ALL leading underscores, not
# one), so whichever check fires first the suggested spelling already passes both. It can come out
# EMPTY — `"_"`, `"___"` — and an unusable `"Declare it as ''."` is worse than no suggestion, so both
# messages omit that clause when `hint` is empty (found on independent review of #306; the underlying
# names changed but the message-accuracy requirement did not).
function _validate_positional_model_name(name::AbstractString)::Nothing
  hint = lstrip(lowercase(name), '_')
  declare_as = isempty(hint) ? "" : " Declare it as '$(hint)'."
  if name != lowercase(name)
    throw(ModelDefinitionError(
      "The model name '$(name)' must be lowercase; PormG lowercases table names when generating DDL " *
      "but quotes them as declared in queries, so this model would migrate the table " *
      "'$(lowercase(name))' and then query '$(name)'.$(declare_as) " *
      "Mapping a model to a fixed mixed-case table: pass db_table = '$(name)' instead."))
  end
  if startswith(name, "_")
    throw(ModelDefinitionError(
      "The model name '$(name)' starts with '_'; a PormG model name is a lowercase logical " *
      "identifier and never carries one.$(declare_as) If the physical table really is named " *
      "'$(name)', pin it explicitly: Models.Model(\"$(isempty(hint) ? "table" : hint)\", " *
      "db_table = \"$(name)\", …). A leading underscore used to be the escape hatch for FIELD names " *
      "colliding with a Julia keyword; that was retired in #317 in favour of db_column, and it never " *
      "applied to model names — a positional name is a plain string, never a Julia kwarg key."))
  end
  return nothing
end

# A DECLARED field name — one written as a Julia keyword argument in a `Model(...)` call, or passed to
# `add_field!` — must not start with '_' (#317). Scope-disciplined exactly like
# `_validate_positional_model_name` above: it checks a leading underscore and NOTHING else. Shape
# validation is deliberately absent, mirroring `db_column`'s own precedent (`_apply_db_table!`), so
# `var"end" = CharField()` — Julia's native non-standard identifier — keeps working.
#
# Deliberately NOT applied to the two `Dict`-taking `Model` methods, for the same reason
# `_validate_positional_model_name` is not: those are how `inspectdb` introspection and the Django
# importer build a model from names read out of a live database or a Python class, where `_id` is a
# legitimate physical column and must pass through untouched.
#
# The message names BOTH readings, because `_end` was genuinely ambiguous under the old hatch — a
# reader cannot tell whether the author meant the column `end` or the column `_end`, and picking one
# silently is how the hatch cost its bugs.
function _validate_declared_field_name(name::AbstractString, model_name::AbstractString)::Nothing
  startswith(name, "_") || return nothing
  bare  = lstrip(name, '_')
  ident = isempty(bare) ? "col" : (bare in reserved_words || bare in MODEL_OPTION_KWARGS ? "$(bare)_" : bare)
  on    = isempty(model_name) ? "" : " on model '$(model_name)'"
  throw(ModelDefinitionError(
    "The field name '$(name)'$(on) starts with '_'. One leading underscore used to be the escape " *
    "hatch for a column whose name is a Julia keyword — `_end = CharField()` declared the column " *
    "`end` — retired in #317 because db_column (#50) states the same thing explicitly and composes " *
    "with db_table (#59). Declare the column you meant:\n" *
    "  • for the column '$(bare)': $(ident) = Models.CharField(db_column = \"$(bare)\")\n" *
    "  • for a column literally named '$(name)': $(ident) = Models.CharField(db_column = \"$(name)\")"))
end

# Pick a legal, collision-free Julia identifier for `column` when generating a model file
# (`Model_to_str`, #317). The real column is pinned by the caller with `db_column`, so this only has to
# produce something that (a) parses as a keyword-argument name, (b) is not peeled as a model option,
# and (c) is unique within the model.
#
# `taken` accumulates names already emitted for this model; `raw_keys` is the model's FULL key set,
# captured BEFORE the loop — without it a sanitized name could steal a column that appears later in
# the sorted iteration (`_id` -> `id` when the model also has a real `id`).
#
# Step 4 appends a DIGIT, never another '_': `end_` + `_` is `end__`, which `format_fild_name` rejects
# as the lookup separator.
function _julia_field_identifier(column::AbstractString,
                                 reserved::Vector{String},
                                 taken::Set{String},
                                 raw_keys::Set{String})::String
  col = String(column)
  # Fast path: a column that is ALREADY a legal declaration keeps its own name, so the common case
  # emits no `db_column` at all. "Legal" here is exactly what the kwargs constructor accepts —
  # `format_fild_name`'s `__`/`@` rejection and `_validate_declared_field_name`'s leading underscore,
  # plus what Julia itself will parse as a keyword-argument name.
  legal = Base.isidentifier(col) && !startswith(col, "_") && !occursin("__", col) &&
          !(col in reserved) && !(col in MODEL_OPTION_KWARGS)
  base = if legal
    col
  else
    b = lstrip(col, '_')
    # Collapse each RUN of non-identifier characters to a single '_' — a one-for-one substitution
    # would turn `a@@b` into `a__b`. Unicode letters and digits are kept: Julia identifiers allow
    # them, so `posição` needs no mangling.
    b = replace(b, r"[^\p{L}\p{Nd}_]+" => "_")
    # `__` is the lookup separator, so it is illegal in a DECLARED name even though it is a perfectly
    # good Julia identifier — squeeze runs of '_' after the substitution above, which can itself
    # create them.
    b = replace(b, r"_{2,}" => "_")
    b = strip(b, '_')
    # A Julia identifier cannot START with a digit, and `2fast_` would still be illegal — prefix,
    # don't suffix.
    (isempty(b) || occursin(r"^\p{Nd}", b)) && (b = "col_$(b)")
    b = rstrip(b, '_')
    isempty(b) ? "col" : String(b)
  end
  # `Base.isidentifier` accepts keywords (`isidentifier("end")` is `true`), so the reserved-word and
  # model-option checks are separate from it, not covered by it.
  ident = (base in reserved || base in MODEL_OPTION_KWARGS) ? "$(base)_" : base
  # Belt and braces for anything the filters above did not anticipate; `col` is always legal.
  Base.isidentifier(ident) || (base = "col"; ident = "col")
  # `ident != col` guards the no-op case: a name that needed no sanitizing keeps its own key, it just
  # must not collide with something already emitted.
  suffix = 2
  while ident in taken || (ident != col && ident in raw_keys)
    ident = "$(base)$(suffix)"
    suffix += 1
  end
  return ident
end

# Disambiguate `ident` against names already claimed elsewhere in the same generated file (#338),
# appending a digit — never another underscore, matching `_julia_field_identifier`'s convention.
# Unlike that function, this has no `raw_keys`-style second concern: a generated file has exactly
# one binding and one positional name per model, not a set of columns a rename must not steal from.
function _dedupe_taken(ident::String, taken::Set{String})::String
  base = ident
  suffix = 2
  while ident in taken
    ident = "$(base)$(suffix)"
    suffix += 1
  end
  return ident
end

"""
    _model_binding_name(name, contants_julia) -> String

The Julia BINDING `Model_to_str` will emit for a model called `name` — derivation only, with no
dedup and no registration. Extracted (#346) because the Django importer has to know the binding of
every class **before** it renders the first one: a cross-app `ForeignKey("core.Spectator")` is rewritten
to the target's binding, and the target may be rendered later in the same file. Two expressions
computing this would be exactly the drift the `isidentifier` guard below exists to prevent, so there
is one, and both callers use it.

The binding must be a legal Julia identifier. `uppercasefirst` alone is not enough once the name can
come from a live table: `inspectdb` on `2fast` or `driver profile` produced source that does not
parse. Fall back to the field sanitizer only when it is not already legal.

The `isidentifier` guard is load-bearing, not an optimization. A child's `ForeignKey` `.to` names the
parent's BINDING and `_resolve_target_model` resolves it against the declared set by binding first
(its table-name fallback, #1601, is a second chance, not the contract), so the binding and `.to`
must be the same expression. Sanitizing unconditionally silently
broke that for every name `uppercasefirst` already made legal: `end` -> `End_` vs `.to = "End"`,
`db_table` -> `Db_table_` vs `Db_table`, `_order` -> `Order` vs `_order`.

Since #360 the introspection sites (`src/migrations/introspection.jl`) call THIS function rather than
bare `uppercasefirst`, so both sides agree for hostile names too, and the importers' pass 1
(`_plan_inspectdb_bindings!`) then rewrites `.to` to the target's final, collision-deduped binding.

A binding is a variable name, so neither the keyword list nor the model options apply to it —
`uppercasefirst` alone escapes every Julia keyword, since they are all lowercase.

`isidentifier` is necessary but NOT sufficient: `Base.isidentifier("_")` is `true`, yet an
ALL-underscore identifier is write-only in Julia — `_ = Model(…)` assigns and then `getfield(mod, :_)`
raises `UndefVarError`. A table named `_` would generate a file that loads and leaves the model
permanently invisible to every binding-based lookup, with no error anywhere. `_order` is fine; only a
name with nothing left after `lstrip` is not.
"""
function _model_binding_name(name::AbstractString, contants_julia::Vector{String}=reserved_words)::String
  plain = uppercasefirst(String(name))
  return (Base.isidentifier(plain) && !isempty(lstrip(plain, '_'))) ? plain :
    uppercasefirst(_julia_field_identifier(String(name), contants_julia, Set{String}(), Set{String}()))
end

# Physical SQL column for a field given its declared identity `name` (#50). Returns
# `db_column` when the field carries a non-empty one, else the field name. The
# default (column == field name) keeps every existing schema unchanged; only fields
# that explicitly set `db_column` map to a differently-named column. `hasproperty`
# keeps this safe for any field type — including synthetic/introspected fields that
# do not carry a `db_column` member.
function field_db_column(field::PormGField, name::AbstractString)::String
  if hasproperty(field, :db_column)
    dbc = getproperty(field, :db_column)
    dbc isa AbstractString && !isempty(dbc) && return String(dbc)
  end
  return String(name)
end
field_db_column(field::PormGField, name::Symbol)::String = field_db_column(field, String(name))

# The same field as a DERIVED table exposes it (#376). A CTE (or any `values()`-projected
# subquery) has no physical columns of its own: its columns ARE the projection ALIASES, because
# the physical name is consumed INSIDE the body (`"Tb"."product_sku" as "sku"`). A field object
# reused to TYPE such a column must therefore stop claiming the base table's `db_column`, or the
# outer query references `"ev"."product_sku"` — a column the CTE does not expose, which both
# backends reject at execution. Clearing the slot makes `field_db_column` fall back to the name it
# is asked about, and at every CTE call site that name IS the alias. This is the column-side half
# of the rule #64 already applies to the CTE side of a `join_field` key.
#
# COPY, never mutate: `_build_cte_custom_model` reuses the REAL model's field objects verbatim, and
# a model is live shared schema state — `Base.deepcopy_internal(::ModelType, …)` shares it on
# purpose. Mutating here would rename the base table's column for every other query.
#
# Rebuilt through the struct's DEFAULT POSITIONAL CONSTRUCTOR rather than `setfield!`, because
# `sIDField` is an IMMUTABLE struct while the other 25 field types are mutable — this is the one
# form that works for both, and `id` appears in nearly every CTE projection. No field struct
# declares an inner constructor, so `T(fields...)` exists for all of them; if one ever does, the
# structural guard in `test/unit/test_db_column.jl` fails.
#
# A type with no `db_column` slot (`sManyToManyField`) and a field that declares none both return
# the IDENTICAL object, so the common path allocates nothing and renders byte-identically. The
# emptiness guard mirrors `field_db_column`'s own test, so `db_column = ""` — already a no-op
# there — is not copied either.
#
# #1599 layer 5: the field is handed over at its concrete type, one arm per member of the closed set (`AnyField`,
# generated below from the union), and each type's rebuild is spelled out argument by argument
# (`_field_rebuilt_without_db_column`). A caller holds the field at the abstract `PormGField` (a CTE column's field
# is inferred from its expression), so the call compiled per field type was a run-time call, and the splat over
# `1:fieldcount(T)` was another: the trimmed `.with(…)` read had no code for `field_without_db_column(::sForeignKey)`.
function field_without_db_column(@nospecialize(field::PormGField))::PormGField
  return _with_any_field(_field_rebuilt_without_db_column, field)::PormGField
end
# `f(field, args...)` with `field` at its concrete type: one arm per member of the closed field set (`AnyField`),
# generated from the union, so a field held at the abstract `PormGField` is handed over without a run-time call
# (#1599 layer 5). Any other value makes the call it made before, one dynamic call behind `@noinline`.
@eval function _with_any_field(f::F, @nospecialize(field), args::Vararg{Any,N}) where {F,N}
  $(Expr(:block, (:(field isa $T && return f(field, args...)) for T in Base.uniontypes(AnyField))...))
  return _with_any_field_other(f, field, args...)
end
@noinline _with_any_field_other(f::F, @nospecialize(field), args::Vararg{Any,N}) where {F,N} = f(field, args...)
@generated function _field_rebuilt_without_db_column(field::T)::PormGField where {T<:PormGField}
  idx = findfirst(==(:db_column), fieldnames(T))
  idx === nothing && return :(field)
  args = [i == idx ? :nothing : :(getfield(field, $i)) for i in 1:fieldcount(T)]
  return quote
    dbc = getfield(field, $idx)
    (dbc isa AbstractString && !isempty(dbc)) || return field
    return $T($(args...))
  end
end

# `model_table_name` / `model_has_db_table` (#59) — the table-level mirror of `field_db_column`
# above — live in `Kernel` and are imported at the top of this module, because layer-2
# `Configuration` needs them and is included before `Models`. See Kernel.jl for the definitions.

# The `ON DELETE` clause a field's `on_delete` MEANS, as SQL. It is the ONE definition of that mapping
# and it is also the only correct way to COMPARE two `on_delete` values: `column_spec` stores the
# rendered clause in `ForeignKeyRef.on_delete`, so comparing two stored values IS the predicate, by
# construction, and the readers render a catalog action through it for the same reason.
#
# Lives here rather than in `Dialect` (where it was defined until #498) because it is field
# vocabulary, not dialect: backend-agnostic by construction — it takes no connection and both the
# PostgreSQL and SQLite renderers call this one definition — and it belongs beside the `on_delete`
# sentinels it interprets. Nothing about include order forces the location any more. It used to:
# `_fk_on_delete_equal`, defined right below here, compared two fields through this function from a
# module included before `Dialect`. That predicate's last `src/` caller was retired by #507 phase 2
# and the predicate itself by #522 (its one remaining test caller asserted a fold the IR now carries
# in the stored clause), together with the equally caller-less `_compare_field_foreign_key`.
#
# The two FOLDS are the point, and are why a second copy of this mapping must never be written:
#   * `DO_NOTHING` and `nothing` both render `NO ACTION` — a database cannot tell them apart, and
#     `_pg_confdeltype_to_on_delete` reads `confdeltype = 'a'` back as `nothing` for exactly that.
#   * `PROTECT` renders `RESTRICT` and is one-way: a round trip can only ever return `RESTRICT`
#     (see the comment above `_pg_confdeltype_to_on_delete` in `migrations/introspection.jl`).
function _foreign_key_on_delete_sql(on_delete::Nothing)::String
  return "NO ACTION"
end

function _foreign_key_on_delete_sql(on_delete)::String
  action = string(on_delete) |> x -> split(x, ".")[end] |> uppercase |> strip
  action = replace(action, " " => "_")

  if action == "SET_NULL"
    return "SET NULL"
  elseif action == "SET_DEFAULT"
    return "SET DEFAULT"
  elseif action == "DO_NOTHING"
    return "NO ACTION"
  elseif action == "PROTECT"
    return "RESTRICT"
  else
    return replace(action, "_" => " ")
  end
end

# #498, kept as the reason the RENDERED clause is what the IR stores: a raw `==` on `on_delete` gets
# MOST pairs right and that is what makes it dangerous. The slot is typed `Union{Function, Nothing}`
# and `_get_on_delete_mode(::AbstractString)` normalizes an introspected `"CASCADE"` to the same
# `Kernel.CASCADE` sentinel a models file declares, so declared-vs-live agrees for CASCADE, RESTRICT,
# SET_NULL, SET_DEFAULT and `nothing` on identity alone. It is exactly the two FOLDS above that it
# gets wrong, and both are silent rather than loud (measured):
#
#     declared PROTECT    vs live RESTRICT   raw ==  ->  false, render ==  ->  true
#     declared DO_NOTHING vs live nothing    raw ==  ->  false, render ==  ->  true
#
# A schema diff that answers "changed" for either proposes a destructive DROP + ADD CONSTRAINT on
# every single `makemigrations`, forever, for a key nobody touched. Hence the IR compares the
# rendering (`ForeignKeyRef.on_delete`), and `_fk_on_delete_equal` — the field-pair predicate that
# used to make the same comparison — is gone since #522.

# Referenced (parent) physical column for a ForeignKey (#50). `pk_field` names a
# field on the target model; resolve it to that field's `db_column` when the target
# model is in scope (the normal query/migration path, where `to` is a resolved
# PormGModel). The verbatim fallback is CORRECT for introspected models: their `to`
# is a String and their `pk_field` is already the physical column, with no
# `db_column` on the reconstructed field.
#
# #1599 layer 3: the target is read at `ModelType`, the one struct PormG defines under `PormGModel`, so
# `fields` is its typed `OrderedDict{String,AnyField}`. Narrowed only to the abstract `PormGModel`, the
# lookup and the `field_db_column` call on its answer dispatched at run time (6 verifier rows per FK
# type, reached once the join walk became static). Any other `PormGModel` takes the same lookup through
# one dynamic call, behind `@noinline`.
function fk_target_column(field::PormGField)::String
  pk = field.pk_field === nothing ? "id" : String(field.pk_field)
  tgt = field.to
  tgt isa ModelType && return _fk_target_lookup(tgt, pk)
  tgt isa PormGModel && return _fk_target_column_other(tgt, pk)
  return pk
end
_fk_target_lookup(tgt::PormGModel, pk::String)::String =
  haskey(tgt.fields, pk) ? field_db_column(tgt.fields[pk], pk) : pk
@noinline _fk_target_column_other(@nospecialize(tgt::PormGModel), pk::String)::String = _fk_target_lookup(tgt, pk)

# ── What field does a key end in? (#2081) ────────────────────────────────────────────────────────
# A ForeignKey or OneToOneField stores a value of the field it references, so its column, its filters and its writes take
# that field's type. The key's own `.type` and `.formatter` are an integer's, whatever it references: read off them, a key
# to a text column was created BIGINT, refused "SEN", and on SQLite turned "007" into 7, which joined and deleted the rows
# of "7". These functions are the one answer; nothing else follows a key.

# The field of `target` a key names: by its name, or by its column's (`inspectdb` writes a renamed key so), which the join and
# the DDL take as it is. `nothing` when it names neither.
function referenced_field_name(target::ModelType, pk_field::String)::Union{Nothing,String}
  haskey(target.fields, pk_field) && return pk_field
  for (name, field) in target.fields
    field_db_column(field, name) == pk_field && return name
  end
  # SQLite and MySQL name a column in any case, and `inspectdb` writes the constraint's spelling of it: `REFERENCES driver(driverid)`
  # over `driverId`. One field that differs in case only is that field.
  found = nothing
  for (name, field) in target.fields
    (lowercase(name) == lowercase(pk_field) || lowercase(field_db_column(field, name)) == lowercase(pk_field)) || continue
    found === nothing || return nothing
    found = name
  end
  return found
end

# The field `field` ends in: itself when it is no key, and a key that references a key is followed. `nothing` when the
# chain cannot be followed: a target still held as a name (`set_models` resolves it; with `scope`, it is looked up among
# that module's models), a name that is no field of the target, or a cycle, which `set_models` refuses.
function key_end_field(field::AnyField, scope::Union{Nothing,Module} = nothing)::Union{Nothing,AnyField}
  for _ in 1:_MAX_KEY_CHAIN
    field isa sRelationalColumn || return field
    to = field.to
    target = to isa ModelType ? to : (to isa AbstractString && scope !== nothing) ? _resolve_target_model(to, scope) : nothing
    target isa ModelType || return nothing
    pk = field.pk_field
    wanted = pk === nothing ? _single_primary_key(target) : String(pk)
    wanted === nothing && return nothing
    name = referenced_field_name(target, wanted)
    name === nothing && return nothing
    field = target.fields[name]
    target._module isa Module && (scope = target._module)
  end
  return nothing
end
# More keys than any schema chains; a longer chain is a cycle.
const _MAX_KEY_CHAIN = 32

function _single_primary_key(model::ModelType)::Union{Nothing,String}
  found = nothing
  for (name, field) in model.fields
    field.primary_key || continue
    found === nothing || return nothing
    found = name
  end
  return found
end

# The field that says what the values of `field`'s column are: the field a key ends in, and any other field itself. A key
# that ends in an integer answers itself: an integer key is `BIGINT` whatever the width of the integer it references, as
# it always was, so nothing about it changes. So does a key PormG cannot follow yet.
#
# Ask it for a type, a formatter or a width, never for a fact about the column itself (`null`, `default`, `unique`,
# `db_column`), which is the key's own.
@inline value_field(field) = field isa sRelationalColumn ? _key_value_field(field) : field
@noinline function _key_value_field(field::sRelationalColumn)::AnyField
  ends = key_end_field(field)
  return ends === nothing || holds_integers(ends) ? field : ends
end
holds_integers(field::AnyField)::Bool = field.type in ("BIGINT", "INTEGER", "SMALLINT", "INTEGER UNSIGNED")

# Referenced (parent) physical TABLE for a ForeignKey (#59) — the table-level sibling of
# fk_target_column above. Single-sourced on `_fk_reference_table` (#388) so the DDL renderer and the
# live-vs-declared field comparison answer "which table does this key point at" the same way:
# `to_table` when introspection recorded one, else the resolved target's `model_table_name`.
#
# #388: a still-unresolved String `.to` now RAISES instead of being lowercased into a table name.
# `.to` is a Julia BINDING (#360/#386), and the lowercase only ever recovered the table by accident —
# it inverts `uppercasefirst`, which is what introspection used to write there. It is false for any
# table whose name is not already a legal identifier: a table `2fast` binds as `Col_2fast` and
# rendered `REFERENCES "col_2fast"`; `driver profile` binds as `Driver_profile` and rendered
# `REFERENCES "driver_profile"`. Both name tables that do not exist, emitted into DDL with no warning.
#
# Nothing here can recover the real name, so the honest answer is to say so. `set_models` already
# refuses an unresolvable target exactly this loudly (`resolve_fk_target!`, strict=true); this makes
# the migration prelude's best-effort path (strict=false) fail at the point of USE rather than hand
# the database an invented identifier that fails later as a missing relation.
# `column` / `model` are OPTIONAL diagnostic context, used only to build the refusal message. A field
# knows its target but not its own name or owner, so without them the error can say *which parent* is
# missing and nothing else — and the realistic failure is a generated file where one filtered-out
# parent is referenced by a dozen children, where "which key" is the entire question. Every one of the
# four call sites has both in scope (`Dialect.create_table`/`alter_field` iterate `model.fields`; the
# planner's two take `model_name` + `field_name` as parameters), so they all pass them. Keyword rather
# than positional so any other caller keeps working unchanged.
function fk_target_table(field::PormGField;
                         column::Union{AbstractString, Symbol, Nothing} = nothing,
                         model::Union{AbstractString, Symbol, PormGModel, Nothing} = nothing)::String
  tbl = _fk_reference_table(field)
  tbl !== nothing && return tbl
  # `.to` is safe to read here: `_fk_reference_table` only reaches its `nothing` return after
  # touching it, so a field without the property has already raised inside it.
  #
  # A BLANK `.to` joins the `nothing` arm rather than being interpolated: `ForeignKey("")` is legal to
  # construct, and quoting it produced "its target  is not a model" — a double space wrapping an empty
  # ANSI pair, which reads as a rendering bug rather than as the missing target it is. `strip`, not
  # `isempty`: `ForeignKey(" ")` is just as unresolvable and produced the identical symptom.
  tgt = field.to
  unset = tgt === nothing || (tgt isa AbstractString && isempty(strip(tgt)))
  named = unset ? "is not set" : "\e[31m$(tgt)\e[0m is not a model in the loaded models"
  where = if column === nothing && model === nothing
    ""
  else
    owner = model isa PormGModel ? model.name : model
    col_part = column === nothing ? "" : " \e[31m$(column)\e[0m"
    owner_part = owner === nothing ? "" : " in \e[32m$(owner)\e[0m"
    " (foreign key$(col_part)$(owner_part))"
  end
  throw(ModelDefinitionError(
    "Cannot determine the table a foreign key references$where: its target $named, so the physical " *
    "table name is unknown. A `to` string names a declared model, by its binding or its model name, and " *
    "PormG will not guess a table name from it. Either declare the target model in the models module " *
    "(giving it db_table=\"…\" when its table name differs from the model name), or — if the file " *
    "was generated with include_table/ignore_table — add the parent's table to that filter and " *
    "re-import, so the key has a model to point at."))
end

# Resolve a relation target to its model within `mod` (#62): a model passes through; a `String`
# names a model `mod` DECLARES (#1601, #1602) — by binding first, then by logical name — or the result
# is `nothing` (the caller picks strictness). Not a lookup of an arbitrary name in the module: a
# binding that holds something else (`position` is `Base.position` inside a models module, #782) is
# simply not a declared model. `fk_target_column` can only honor a referenced parent's `db_column`
# once `field.to` is a resolved model, so both model-load lifecycles (runtime `set_models`, the
# migration prelude) write the resolution back via this helper.
function _resolve_target_model(to, mod::Module)::Union{ModelType, Nothing}
  to isa ModelType && return to
  set = _model_set(mod)
  set === nothing && return nothing
  return _resolve_target_model(to, set)
end

# The set form registration uses (#1606): it reads the models the set holds, no module binding.
function _resolve_target_model(to, set::ModelSet)::Union{ModelType, Nothing}
  to isa ModelType && return to
  to isa AbstractString || return nothing
  declared = _declared_models(set)
  ref = String(to)
  for (binding, model) in declared
    String(binding) == ref && return model
  end
  target = format_model_name(ref)
  for (_, model) in declared
    format_model_name(model.name) == target && return model
  end
  return nothing
end

# The strict form, for registration (#1601): the declared model `to` names, or a refusal naming the
# target and the models the module declares.
function _declared_target(lookup::Union{Module, ModelSet}, to, model::PormGModel,
                          field_name::AbstractString, kind::String)::ModelType
  resolved = _resolve_target_model(to, lookup)
  resolved === nothing || return resolved
  set = lookup isa ModelSet ? lookup : _model_set(lookup)
  mod = lookup isa ModelSet ? lookup.mod : lookup
  listed = set === nothing || isempty(set.bindings) ? "none" : join(set.bindings, ", ")
  throw(ModelDefinitionError(
    "The model $(to) in the $(kind) $(field_name) in the model $(model.name) is not one of the " *
    "models $(mod) declares (`Models.@models`: $(listed)). Name a declared model's binding or " *
    "model name, or pass the model itself."))
end

# A relation target as text for a message, from its declared type — never `string` of an untyped
# value on the registration path (#1346, #1604).
_target_label(to)::String = to isa AbstractString ? String(to) : to isa ModelType ? to.name : "nothing"

"""
    resolve_fk_target!(field, field_name, model_name, lookup; strict) -> Union{PormGModel, Nothing}

Single source (#65) of the FK/O2O "resolve target → write-back `field.to` → default `pk_field`" step that
both model-load lifecycles share — the runtime path (`set_models`) and the migration prelude
(`_load_current_models` → `_resolve_fk_targets_and_pk!`). Side-effect-free with respect to globals: it
mutates only `field.to`/`field.pk_field`, never `REGISTERED_MODULES`, `Configuration`, or reverse relations.

`strict=true` (runtime) throws [`ModelDefinitionError`](@ref) on an unresolvable target; `strict=false`
(migrations) is best-effort — it leaves `field.to` a string, emits a `@debug`, and returns `nothing`, which
skips the `pk_field` default (so an unresolved field keeps both its string `.to` and a `nothing`
`.pk_field`). The statement order is load-bearing: the strict throw fires *before* the write-back so the
message still names the originally-declared target string.

The docstring said `ArgumentError` until #388 — it had been wrong since the #231/#239 taxonomy landed, and
was the last place still promising the retired type for this call. `test_docs_error_type_drift.jl` cannot
catch it: the function is not `public`, so `api.md` never renders this docstring.

An unresolved `.to` is no longer usable downstream: `fk_target_table` refuses to derive a physical table
from a binding (#388), so `strict=false` defers the failure to the point of use rather than suppressing it.

`field` is left untyped because `sForeignKey`/`sOneToOneField` — and the `sRelationalColumn` alias
over them — are defined later in the load order (in `models/fields.jl`); both call sites already
guard with `field isa sRelationalColumn`, so only FK/O2O fields (which carry `.to`/`.pk_field`)
ever reach here.
"""
function resolve_fk_target!(field, field_name::AbstractString,
                            model_name::AbstractString, lookup::Union{Module, ModelSet};
                            strict::Bool)::Union{ModelType, Nothing}
  resolved = _resolve_target_model(field.to, lookup)
  if resolved === nothing
    strict && throw(ModelDefinitionError(
      "The model $(_target_label(field.to)) in the field $field_name in the model $model_name is not defined: it " *
      "is not one of the models $(lookup isa ModelSet ? lookup.mod : lookup) declares " *
      "(`Models.@models`)."))
    @debug "makemigrations: FK target $(field.to) of field $field_name in model $model_name names no declared model (a binding or a model name) in the models module; leaving as a string"
    return nothing
  end
  # #62: persist the resolved target so `fk_target_column` honors a referenced parent's db_column for
  # string-declared FKs too. Idempotent on reload (a resolved `.to` resolves to itself).
  field.to = resolved
  if field.pk_field === nothing
    pk_sym = get_model_pk_field(resolved)
    pk_sym !== nothing && (field.pk_field = string(pk_sym))
  else
    # #2081: written in another letter case (`inspectdb` copies the constraint's), it takes the field's own spelling, which every
    # statement quotes. Here, before the relations are wired: they keep a copy of it.
    pk = String(field.pk_field)
    own = _own_spelling(resolved, pk)
    own == pk || (field.pk_field = own)
  end
  return resolved
end
# `pk_field` as `target` spells it, when it differs in letter case only; any other text as it is.
function _own_spelling(target::PormGModel, pk::String)::String
  target isa ModelType || return pk
  name = referenced_field_name(target, pk)
  return name === nothing || name == pk || field_db_column(target.fields[name], name) == pk ? pk : name
end

# Resolve a field-name string to its physical column within `model` (db_column when
# the named field carries one), verbatim when the name is not a field of `model`. For
# call sites that hold only a model + a field-name string — e.g. reverse-relation join
# keys read off a `ReverseRelation` (#50). A strict no-op without db_column.
function model_column(model::PormGModel, name::AbstractString)::String
  haskey(model.fields, name) ? field_db_column(model.fields[name], name) : String(name)
end

# True when any field of `model` declares a non-empty db_column (#50). Lets write paths
# skip the physical-column → field-name result remap on the common path (no db_column).
function model_has_db_column(model::PormGModel)::Bool
  for (_, f) in model.fields
    if hasproperty(f, :db_column)
      dbc = getproperty(f, :db_column)
      dbc isa AbstractString && !isempty(dbc) && return true
    end
  end
  return false
end

#═══════════════════════════════════════════════════════════════════════════════
# SECTION: Model-level constraints (composite uniqueness · #19)
#═══════════════════════════════════════════════════════════════════════════════
# A model-level UNIQUE spanning one or more columns — Django's `unique_together`,
# spelled here as named `UniqueConstraint` objects (the Django 2.2+/SQLAlchemy form).
# Declared via the `constraints=` kwarg on `Model(...)`; materialized by the migration
# planner as a `CREATE UNIQUE INDEX` (portable, byte-identical on PostgreSQL and SQLite),
# reusing the exact primitive the auto ManyToManyField join-table index already uses.
# `name === nothing` ⇒ the planner derives `<table>_<cols>_uniq` (mirrors the M2M
# auto-index naming convention). This is NOT a `PormGField` — it carries no column of
# its own; it references existing fields by name.
"""
    UniqueConstraint(; fields, name = nothing)
    UniqueConstraint(; fields, condition, name)
    UniqueConstraint(; expressions, condition = nothing, name)

Require a combination of columns to be unique together — Django's `Meta.unique_together`, spelled as
a named constraint object. Pass it to [`Model`](@ref) through `constraints =`; a single-column rule
is the field option `unique = true` instead.

`condition` and `expressions` are Django's: a **partial** unique constraint, enforced only on the rows
the condition matches (`condition = "position IS NOT NULL"` over a sprint's `(raceid, position)` — one
classified finisher per position, retirements aside), and a **functional** one, unique over SQL expressions
(`expressions = ("lower(driverref)",)`). Both are SQL text under the [`Index`](@ref) contract — physical
unqualified columns, checked only for what would change the statement — `fields` and `expressions`
are exclusive, and either needs a `name`. Each becomes a `CREATE UNIQUE INDEX … WHERE …` on both
engines, owned through the hashed `pormg:index:<hash>` marker as an expression or partial `Index` is
(#934).

`fields` names fields **on this model** — one name, or an iterable of them. Foreign keys are
referenced by their field name and resolved to the physical column (honoring `db_column`), and the
declared case is preserved, so name each field exactly as it was declared.

`name` is the index name. Omitted, the migration planner derives `<table>_<cols>_uniq`, matching the
automatic many-to-many index convention, and accepts whatever an existing index over the same columns
is called. Given, it is intent: an existing index under another name is renamed to it. Names are
unique per PostgreSQL schema and per SQLite database, and PostgreSQL keeps only 63 bytes of one —
`makemigrations` refuses a plan that would create one name twice, as stored, or create one another
table's index still holds.

Invalid declarations raise `ModelDefinitionError` as early as they can be detected: no fields, a
repeated field, or a blank `name` fails here in the constructor; a field that does not exist on the
model, a `ManyToManyField` (it owns no column), or two constraints sharing a name fail when the
model is built.

!!! note "Diffed like a column"
    Each constraint becomes a `CREATE UNIQUE INDEX` — identical on PostgreSQL and SQLite. On a table
    that already exists `makemigrations` plans adding, removing, re-columning and renaming one
    (#161), and matches it to the live schema by its columns, so a `UNIQUE (…)` constraint adopted
    from Django satisfies it. A composite the model does NOT declare is planned for removal, which
    `migrate` treats as destructive.

# Examples
```julia
Constructor_engine::Models.ModelType = Models.Model("constructor_engines",
  id                  = Models.IDField(),
  constructorid       = Models.ForeignKey(Constructor, pk_field = "constructorid", on_delete = "CASCADE"),
  year                = Models.IntegerField(),
  engine_manufacturer = Models.CharField(max_length = 50),
  constraints = [
    Models.UniqueConstraint(fields = ("constructorid", "year"), name = "uniq_constructor_year"),
  ],
)
```

which migrates to:

```sql
CREATE UNIQUE INDEX "uniq_constructor_year"
  ON "constructor_engines" ("constructorid", "year");
```

See also [`Model`](@ref).
"""
function UniqueConstraint(; fields = nothing, expressions = nothing, condition = nothing,
                          name::Union{AbstractString, Nothing} = nothing)
  # Django's rule, as for `Index`: over fields OR over expressions — never both, never neither.
  fields !== nothing && expressions !== nothing && throw(ModelDefinitionError(
    "UniqueConstraint takes fields or expressions, not both; write a column as an expression " *
    "(\"surname\") to mix the two"))
  fields === nothing && expressions === nothing && throw(ModelDefinitionError(
    "UniqueConstraint requires fields or expressions"))
  exprs = _index_sql_texts(expressions, "UniqueConstraint")
  cond = _index_condition(condition, "UniqueConstraint")
  # Expressions that are all bare columns, with no condition, ARE a plain unique constraint over those
  # columns — `Index`'s rule, for `Index`'s reason: the catalog reads it back as columns.
  !isempty(exprs) && cond === nothing && all(e -> occursin(_BARE_COLUMN_RE, e), exprs) &&
    throw(ModelDefinitionError(
      "UniqueConstraint expressions $(exprs) name only columns, which is a plain unique constraint: " *
      "declare it with fields = (…) naming the fields those columns belong to"))
  cols = fields === nothing ? String[] : _normalize_constraint_fields(fields)
  fields !== nothing && isempty(cols) && throw(ModelDefinitionError("UniqueConstraint requires at least one field"))
  length(unique(cols)) == length(cols) ||
    throw(ModelDefinitionError("UniqueConstraint has duplicate fields: $(cols)"))
  # A blank name would render as an empty (invalid) index identifier; require nothing (auto-derive)
  # or a real name.
  name !== nothing && isempty(strip(name)) &&
    throw(ModelDefinitionError("UniqueConstraint name must be non-empty (pass name=nothing to auto-derive)"))
  # Django requires a name on every UniqueConstraint; PormG derives one for a plain constraint, but a
  # name derived from the columns could not say what SQL text the index holds (`Index`'s rule).
  (!isempty(exprs) || cond !== nothing) && name === nothing && throw(ModelDefinitionError(
    "UniqueConstraint $(isempty(exprs) ? "on $(cols) with a condition" : "over expressions $(exprs)") " *
    "needs an explicit name="))
  return UniqueConstraint(cols, name === nothing ? nothing : String(name), exprs, cond)
end

# Whether a `UniqueConstraint` holds SQL text — a unique functional or partial index (#934).
_unique_holds_text(c::UniqueConstraint)::Bool = !isempty(c.expressions) || c.condition !== nothing

# Accept a single field name (Symbol/String) or an iterable of them; normalize each via
# `format_fild_name` so declared names match the model's field-dict keys (#57 is
# case-sensitive). A lone String must NOT be iterated char-by-char — the scalar method
# below is more specific and wins dispatch for Symbol/AbstractString.
#
# `label` names the declaring type in the error message; `Index` (#347) shares this helper with
# `UniqueConstraint`, and a message that named the wrong one would send the reader to the wrong
# declaration.
_normalize_constraint_fields(f::Union{Symbol, AbstractString}, label::AbstractString = "UniqueConstraint")::Vector{String} = String[format_fild_name(String(f))]
function _normalize_constraint_fields(f, label::AbstractString = "UniqueConstraint")::Vector{String}
  out = String[]
  for x in f
    (x isa Symbol || x isa AbstractString) ||
      throw(ModelDefinitionError("$(label) fields must be Symbol or String, got $(typeof(x))"))
    push!(out, format_fild_name(String(x)))
  end
  return out
end

"""
    CheckConstraint(; condition, name)

A table-level `CHECK` — Django's `CheckConstraint`. Pass it to [`Model`](@ref) through
`constraints =`, beside any [`UniqueConstraint`](@ref)s.

`condition` is **SQL**, sent to both engines exactly as written, over the table's **physical**
column names (`db_column`, where a field sets one) and unqualified — `grid >= 0`, never
`result.grid >= 0`, which would not survive a SQLite table rebuild. It is not a `Q(...)` expression:
a CHECK is DDL, which takes no bind parameters, so there is nothing to translate one into. Like
`db_default`, it is author-written schema text; PormG checks it only for the typos that would
silently change the statement it lands in — a `--` or `/*` comment, an unterminated quote, a
top-level `;` or `,` — and for the quotes only one engine can see the end of: an `E'…'` string, a
backslash right before a quote, a dollar quote, a backtick (#934).

`name` is **required**: it is the constraint's identity. PostgreSQL rewrites a stored condition's
text (`pg_get_constraintdef` re-parenthesises and re-casts it), so a condition is never matched by
its text alone. At most 63 bytes, PostgreSQL's limit, on both engines.

Invalid declarations raise `ModelDefinitionError`: a missing or blank `name`, a name longer than 63
bytes, a missing or malformed `condition` here in the constructor; two constraints sharing a name
when the model is built.

!!! note "Diffed by name, changed through a stored marker"
    PormG stores a hash of the declared condition beside every CHECK it creates — in
    `COMMENT ON CONSTRAINT` on PostgreSQL, in an SQL comment inside the constraint on SQLite — and
    that marker is how `makemigrations` sees a changed condition (it plans a replace) and knows the
    constraint is PormG's: one the model no longer declares is dropped. A CHECK written by hand
    carries no marker and is never planned away — but on SQLite any table rebuild drops it, as it
    always has, with a warning. Adding, changing or removing a CHECK on SQLite is itself a table
    rebuild, so it needs `migrate(destructive = true)`; on PostgreSQL a replace or a drop does too.
    Rows that violate a new condition make the migration fail, on both engines.

# Examples
```julia
Result::Models.ModelType = Models.Model("result";
  resultid = Models.IDField(),
  grid     = Models.IntegerField(),
  laps     = Models.IntegerField(),
  constraints = [
    Models.CheckConstraint(condition = "grid >= 0 AND grid <= 40", name = "result_grid_range"),
    Models.CheckConstraint(condition = "laps >= 0", name = "result_laps_non_negative"),
  ],
)
```

See also [`Model`](@ref), [`UniqueConstraint`](@ref).
"""
function CheckConstraint(; condition::Union{AbstractString, Nothing} = nothing,
                         name::Union{AbstractString, Nothing} = nothing)
  (name === nothing || isempty(strip(name))) && throw(ModelDefinitionError(
    "CheckConstraint requires a non-empty name — it is the constraint's identity, because " *
    "PostgreSQL rewrites a stored condition's text"))
  sizeof(name) <= 63 || throw(ModelDefinitionError(
    "CheckConstraint name '$(name)' is $(sizeof(name)) bytes; PostgreSQL keeps at most 63, so a longer " *
    "name would be stored truncated and never match its declaration again. Shorten it"))
  (condition === nothing || isempty(strip(condition))) &&
    throw(ModelDefinitionError("CheckConstraint '$(name)' requires a condition"))
  is_valid_db_default_sql(condition) || throw(ModelDefinitionError(
    "CheckConstraint '$(name)' condition is not well-formed SQL: $(repr(String(condition))). It must " *
    "not contain a `--` or `/*` comment, an unterminated quote, a `;` or `,` outside parentheses, an " *
    "`E'…'` string, a backslash right before a quote, a dollar quote or a backtick — " *
    "each would silently change the statement the CHECK is rendered into"))
  return CheckConstraint(String(condition), String(name))
end

# Everything `constraints =` accepts. Split by kind as soon as it is read: `_apply_unique_constraints!`
# and `declared_composites` see only UniqueConstraints, `_apply_check_constraints!` only
# CheckConstraints, each stored under its own cache key.
const _ModelConstraint = Union{UniqueConstraint, CheckConstraint}

# Coerce the `constraints=` argument (one constraint, an iterable of them, or nothing) into a
# concrete Vector. Anything that is not a UniqueConstraint or a CheckConstraint is an error.
_as_constraint_vector(::Nothing)::Vector{_ModelConstraint} = _ModelConstraint[]
_as_constraint_vector(c::_ModelConstraint)::Vector{_ModelConstraint} = _ModelConstraint[c]
function _as_constraint_vector(cs)::Vector{_ModelConstraint}
  out = _ModelConstraint[]
  # A non-iterable value is `constraints = Models.CharField()` — a column named `constraints`, eaten
  # by the option peel. Name the option and the fix instead of raising a bare `MethodError:
  # no method matching iterate(::sCharField)` (#347; the `indexes` sibling below carries the same).
  applicable(iterate, cs) || throw(ModelDefinitionError(
    "`constraints` must be a UniqueConstraint, a CheckConstraint or a collection of them, got $(typeof(cs)). " *
    "`constraints` is a model-level option, so a COLUMN of that name must be pinned with " *
    "db_column: other_name = Models.CharField(db_column = \"constraints\")"))
  for c in cs
    c isa _ModelConstraint || throw(ModelDefinitionError(
      "`constraints` must contain UniqueConstraint or CheckConstraint objects, got $(typeof(c))"))
    push!(out, c)
  end
  return out
end

# The names a model's constraints already hold, of either kind — one namespace per model, so a
# UniqueConstraint and a CheckConstraint cannot share a name whichever is applied first.
_declared_unique_constraints(model::PormGModel)::Vector{UniqueConstraint} = model.cache.unique_constraints
# The `(owner, related)` columns of an auto many-to-many join table's own unique index, or `nothing`
# for any other model: the index PormG adds there is no declared constraint (#1267 reads it as a key).
function _auto_join_unique_columns(model::PormGModel)::Union{Tuple{String, String}, Nothing}
  auto = model.cache.many_to_many_auto
  auto === nothing && return nothing
  return (auto.owner_column, auto.related_column)
end
_constraint_names(model::PormGModel, kind::Symbol)::Set{String} = kind === :unique ?
  Set{String}(String(c.name) for c in _declared_unique_constraints(model) if c.name !== nothing) :
  Set{String}(c.name for c in declared_check_constraints(model))

"""
    declared_check_constraints(model) -> Vector{CheckConstraint}

The [`CheckConstraint`](@ref)s `model` declares, in declaration order; empty when it declares none.
"""
declared_check_constraints(model::PormGModel)::Vector{CheckConstraint} = model.cache.check_constraints

# Validate declared UniqueConstraints against the built model and store them in `cache`'s
# `unique_constraints` slot (so `strip_many_to_many_fields` carries them with the rest of the
# cache). Each referenced field must exist on the model and be a concrete column (not a
# ManyToManyField, which has no column of its own).
#
# Only the UniqueConstraints of the list (#742): a CheckConstraint is `_apply_check_constraints!`'s,
# and a list holding only checks leaves the slot empty, as no constraints did.
function _apply_unique_constraints!(model::ModelType, constraints)::ModelType
  list = UniqueConstraint[c for c in _as_constraint_vector(constraints) if c isa UniqueConstraint]
  isempty(list) && return model
  seen_names = Set{String}()
  check_names = _constraint_names(model, :check)
  for c in list
    for fname in c.fields
      haskey(model.fields, fname) || throw(ModelDefinitionError(
        "UniqueConstraint references unknown field '$(fname)' on model '$(model.name)'. " *
        "Declared fields: $(sort(collect(keys(model.fields))))"))
      is_many_to_many_field(model.fields[fname]) && throw(ModelDefinitionError(
        "UniqueConstraint field '$(fname)' on model '$(model.name)' is a ManyToManyField; " *
        "composite uniqueness must reference concrete columns"))
    end
    # Two constraints sharing an explicit name collide into one index (the plan keys on the name);
    # reject it here for a clear, early error instead of a silent drop at planning time.
    if c.name !== nothing
      (c.name in seen_names || c.name in check_names) && throw(ModelDefinitionError(
        "Duplicate UniqueConstraint name '$(c.name)' on model '$(model.name)'; " *
        "constraint names must be unique within a model"))
      push!(seen_names, c.name)
    end
  end
  model.cache.unique_constraints = list
  return model
end

# The CheckConstraints of `constraints =` (#742), stored in `cache` beside the UniqueConstraints and
# carried the same way. The constructor has already checked each one alone; what needs the model is
# the name, which must be unique among ALL the model's constraints. The condition's column names are
# not checked: it is SQL, and the database reports an unknown column when the CHECK is created.
function _apply_check_constraints!(model::ModelType, constraints)::ModelType
  list = CheckConstraint[c for c in _as_constraint_vector(constraints) if c isa CheckConstraint]
  isempty(list) && return model
  taken = _constraint_names(model, :unique)
  seen = Set{String}()
  for c in list
    (c.name in seen || c.name in taken) && throw(ModelDefinitionError(
      "Duplicate constraint name '$(c.name)' on model '$(model.name)'; constraint names must be " *
      "unique within a model"))
    push!(seen, c.name)
  end
  model.cache.check_constraints = list
  return model
end

#═══════════════════════════════════════════════════════════════════════════════
# SECTION: Model-level indexes (composite, non-unique · #347)
#═══════════════════════════════════════════════════════════════════════════════
# A plain INDEX spanning one or more columns — Django's `Meta.indexes`. Declared via the
# `indexes=` kwarg on `Model(...)`; materialized by the migration planner as a `CREATE INDEX`
# (identical on PostgreSQL and SQLite), reusing the very `Dialect.create_index` primitive the
# per-field `db_index=true` path already calls — that one simply never passes more than one
# column. `name === nothing` ⇒ the planner derives `<table>_<cols>_idx`, the plain sibling of
# `UniqueConstraint`'s `<table>_<cols>_uniq`. Like `UniqueConstraint` this is NOT a `PormGField`:
# it carries no column of its own, it references existing fields by name. Since #29 it may also carry
# an access method, per-column directions and operator classes; such an index is rendered with the
# `pormg:index` ownership marker (see `INDEX_MARKER` in `src/column_ir.jl`).
"""
    Index(; fields, name = nothing, method = "btree", opclasses = nothing, condition = nothing)
    Index(; expressions, name, method = "btree", condition = nothing)

Index one or more columns — Django's `Meta.indexes`. Pass it to [`Model`](@ref) through
`indexes =`.

An `Index` is a read-performance declaration, not a rule: it constrains nothing. For a composite
uniqueness *guarantee* use [`UniqueConstraint`](@ref), which is a `CREATE UNIQUE INDEX` and rejects
duplicate rows.

- `fields` names the indexed fields on this model. **The order is significant**: an index over
  `("raceid", "lap")` serves a lookup by `raceid`, or by `raceid` *and* `lap` together, but not one
  by `lap` alone. A leading `-` makes that column **descending**, as in Django: `"-points"`. Foreign
  keys are referenced by their field name and resolved to the physical column (honoring
  `db_column`), and the declared case is preserved, so name each field exactly as it was declared.
- `name` is the index name. Omitted, the migration planner derives
  `<table>_<cols>[_<method>]_idx`, where a descending column contributes `<col>_desc`; the naming
  rules are [`UniqueConstraint`](@ref)'s.
- `method` is the PostgreSQL access method: `"btree"` (the default), `"hash"`, `"gist"`,
  `"spgist"`, `"gin"` or `"brin"` — a `Symbol` works too. Only b-tree supports a descending column,
  and `hash` and `spgist` index a single column.
- `opclasses` gives each field an operator class, Django's `opclasses`: one entry per field, with
  `nothing` for the column's default class — `opclasses = ("jsonb_path_ops",)`. Each is a lower-case,
  unqualified identifier, and an index that names one must also have a `name`.

- `expressions` indexes the result of SQL expressions instead of columns — a **functional**
  index: `expressions = ("lower(surname)",)`. Give `fields` or `expressions`, not both, as in Django.
- `condition` makes the index **partial**: only rows matching it are indexed —
  `condition = "position IS NOT NULL"`. It combines with either `fields` or `expressions`.
- `include` makes it a **covering** index, PostgreSQL's `INCLUDE (…)`: field names whose values the
  index carries without sorting by them — `include = ("points",)`. It needs a `name`, works with the
  `btree`, `gist` and `spgist` methods, and may not repeat a key field. PostgreSQL-only (#934).

`method` other than `"btree"`, `opclasses` and `include` are PostgreSQL features. `makemigrations` refuses them
on SQLite with `BackendCapabilityError` rather than creating a different index; a descending column
works on both engines.

**Expression and partial indexes.** `expressions` and `condition` are **SQL**, sent to both engines exactly as written — the
[`CheckConstraint`](@ref) contract: over the table's **physical** column names, unqualified, and not
a `Q(...)` expression, because DDL takes no bind parameters. PormG checks the text only for the typos
that would silently change the statement it lands in — a `--` or `/*` comment, an unterminated quote,
a top-level `;` or `,` (so each entry of `expressions` is exactly one index member). Both engines
support both kinds; write SQL both understand when a model runs on both.

- Each expression is one index member, written as PostgreSQL's index-element syntax: a function call
  (`"lower(surname)"`), or any other expression **in parentheses** (`"(points * 2)"`). A collation,
  an operator class or a direction goes inside the text — `"surname COLLATE \"C\""`,
  `"lower(surname) text_pattern_ops"`, `"lower(surname) DESC"` — so `opclasses` is refused beside
  `expressions`. PostgreSQL also requires every function in it to be `IMMUTABLE`.
- `name` is **required**, as in Django: a derived name could not say what the text indexes.
- **Changing the text** is a drop and a create of the index, which `migrate` treats as destructive.
  PostgreSQL stores a rewritten form of the text (`lower(surname::text)`), so PormG cannot compare
  your declaration with it; it stores a hash of the declared text in the index's ownership marker,
  `pormg:index:<hash>`, and compares that.
- **Renaming or removing a column the text names** is refused by `makemigrations` with
  `InvalidMigrationError` until the text no longer names it: PormG does not rewrite your SQL.

!!! warning "One plain column is `db_index = true`, not a one-field `Index`"
    A single-column `Index` that is b-tree, ascending and uses the default operator class is
    rejected. It is unrepresentable *in both directions*: such a `CREATE INDEX` is byte-identical
    whether `db_index = true` or an `Index` emitted it, so introspection reads it back as
    `db_index`, and a model declaring it would compare unequal to its own live table forever.
    Declare `db_index = true` on the field instead. A one-column index with a `method`, a `-` or an
    operator class is a different index, and is accepted — and so is a partial one, which its
    `condition` makes different, and a covering one, which its `include` does.

Invalid declarations raise `ModelDefinitionError` as early as they can be detected: a plain index on
fewer than two fields, a repeated field (`"lap"` and `"-lap"` repeat it), an unknown `method`, a
descending column on a method other than `"btree"`, more than one member on `hash` or `spgist`, both
or neither of `fields` and `expressions`, a blank or malformed expression or `condition`, either one
without a `name`, `opclasses` beside `expressions`,
`opclasses` of the wrong length or shape, `opclasses` without a `name`, an `include` without a `name`,
repeating a key field or itself, or beside a method other than `btree`/`gist`/`spgist`, or a blank `name` fails here
in the constructor; a field that does not exist on the model, a `ManyToManyField` (it owns no
column), or two indexes sharing a name fail when the model is built. An index whose name collides
with another index's — a `UniqueConstraint`'s, or one on another table — fails at migration
planning, where every name is known.

!!! note "Diffed like a column"
    On a table that already exists `makemigrations` plans adding, removing, changing and renaming an
    `Index` (#161), exactly as for [`UniqueConstraint`](@ref). A plain index the models file does not
    declare is planned for removal. An index with a `method`, a descending column or an operator
    class is removed only when PormG created it: PormG marks every such index it creates, and one
    written by hand is never planned away — declaring it adopts it. `inspectdb` reads all of them
    back, so a model generated from a live database declares every one.

# Examples
```julia
Result::Models.ModelType = Models.Model("result",
  resultid = Models.IDField(),
  raceid   = Models.ForeignKey(Race, pk_field = "raceid", on_delete = "CASCADE"),
  driverid = Models.ForeignKey(Driver, pk_field = "driverid", on_delete = "RESTRICT"),
  points   = Models.FloatField(),
  indexes = [
    Models.Index(fields = ("raceid", "-points"), name = "result_race_points_idx"),
  ],
)
```

which migrates to:

```sql
CREATE INDEX "result_race_points_idx"
  ON "result" ("raceid", "points" DESC);
```

On PostgreSQL that statement is followed by `COMMENT ON INDEX "result_race_points_idx" IS
'pormg:index';` — the ownership marker. A prefix search on a driver's surname, under a database
locale other than `C`, needs the pattern operator class:

```julia
Models.Index(fields = ("surname",), opclasses = ("varchar_pattern_ops",),
             name = "driver_surname_pattern_idx")
```

See also [`Model`](@ref), [`UniqueConstraint`](@ref).
"""
function Index(; fields = nothing, expressions = nothing, condition = nothing,
               name::Union{AbstractString, Nothing} = nothing,
               method::Union{AbstractString, Symbol} = "btree", opclasses = nothing, include = nothing)
  # Django's rule: an index is over fields OR over expressions — never both, never neither.
  fields !== nothing && expressions !== nothing && throw(ModelDefinitionError(
    "Index takes fields or expressions, not both; write a column as an expression " *
    "(\"surname\") to mix the two"))
  fields === nothing && expressions === nothing && throw(ModelDefinitionError(
    "Index requires fields or expressions"))
  exprs = _index_sql_texts(expressions)
  cond = _index_condition(condition)
  # Expressions that are all bare column names, with no condition, ARE a column index: the database
  # stores them as plain columns, so it reads back as one and `inspectdb` would declare `fields` — or,
  # at one column, nothing at all, and the next plan would drop it. Spell it with `fields` instead.
  !isempty(exprs) && cond === nothing && all(e -> occursin(_BARE_COLUMN_RE, e), exprs) &&
    throw(ModelDefinitionError(
      "Index expressions $(exprs) name only columns, which is a column index: declare it with " *
      "fields = (…) naming the fields those columns belong to (or db_index = true on a single field)"))
  raw = fields === nothing ? String[] : _normalize_constraint_fields(fields, "Index")
  cols = String[]
  descending = Bool[]
  for f in raw
    # Django's spelling: a leading `-` is a descending column. Exactly one, before a real name.
    desc = startswith(f, "-")
    bare = desc ? f[nextind(f, firstindex(f)):end] : f
    (isempty(bare) || startswith(bare, "-")) && throw(ModelDefinitionError(
      "Index field $(repr(f)) is not a field name; prefix a name with a single '-' for a " *
      "descending column, as in \"-points\""))
    push!(cols, bare)
    push!(descending, desc)
  end
  m = lowercase(String(method))
  m in INDEX_METHODS || throw(ModelDefinitionError(
    "Index method $(repr(String(method))) is not one PormG supports; use one of " *
    "$(join(repr.(INDEX_METHODS), ", "))"))
  # Django's rule too: an expression carries its own operator class (`OpClass(...)` there, the text
  # here), so a per-member list beside it would have nothing to attach to.
  !isempty(exprs) && opclasses !== nothing && throw(ModelDefinitionError(
    "Index opclasses applies to fields; with expressions, write the operator class inside the " *
    "expression text, as in \"lower(surname) text_pattern_ops\""))
  ocs = _index_opclasses(opclasses, length(cols))
  inc = _index_include_fields(include)
  holds_text = !isempty(exprs) || cond !== nothing
  advanced = m != "btree" || any(descending) || any(!isnothing, ocs) || holds_text || !isempty(inc)
  # A PLAIN one-column index is `db_index`, and the rule is hard, not stylistic — see the
  # docstring's warning: the two are byte-identical in the catalog, so a one-field plain Index would
  # make `makemigrations` propose dropping its own index on every run. An advanced one is a
  # different index: the `db_index` readers refuse every advanced shape (#847) and every index PormG
  # marks, so nothing else can read it as `db_index`.
  !advanced && length(cols) < 2 && throw(ModelDefinitionError(
    "Index requires at least two fields, got $(isempty(cols) ? "none" : repr(cols)); " *
    "a single-column index is the field option db_index = true, unless it is descending, has a " *
    "method, names an opclass, has a condition or includes payload columns"))
  members = isempty(exprs) ? length(cols) : length(exprs)
  members == 0 && throw(ModelDefinitionError("Index requires at least one field"))
  length(unique(cols)) == length(cols) ||
    throw(ModelDefinitionError("Index has duplicate fields: $(cols)"))
  # PostgreSQL only orders b-tree indexes (`amcanorder`); it would refuse the statement at migrate.
  # A direction written inside an expression's text is the author's SQL, as everything there is.
  any(descending) && m != "btree" && throw(ModelDefinitionError(
    "Index method \"$(m)\" does not support a descending column; only \"btree\" is ordered"))
  m in ("hash", "spgist") && members > 1 && throw(ModelDefinitionError(
    "Index method \"$(m)\" indexes a single $(isempty(exprs) ? "column" : "member"), got $(members): " *
    "$(isempty(exprs) ? cols : exprs)"))
  # A blank name would render as an empty (invalid) index identifier; require nothing (auto-derive)
  # or a real name.
  name !== nothing && isempty(strip(name)) &&
    throw(ModelDefinitionError("Index name must be non-empty (pass name=nothing to auto-derive)"))
  # Django's rule ("An index must be named to use opclasses"): the derived name would not say which
  # operator class the index uses, so two indexes over one column would derive the same name.
  any(!isnothing, ocs) && name === nothing && throw(ModelDefinitionError(
    "Index on $(cols) names an opclass, so it needs an explicit name="))
  # Django's rule for expressions and `condition` alike, and for the same reason: a name derived from
  # the columns could not say what the SQL text indexes.
  holds_text && name === nothing && throw(ModelDefinitionError(
    "Index $(isempty(exprs) ? "on $(cols) with a condition" : "over expressions $(exprs)") " *
    "needs an explicit name="))
  if !isempty(inc)
    # #934. PostgreSQL's covering indexes: b-tree and GiST (PostgreSQL 11+), SP-GiST (14+). Hash, GIN
    # and BRIN refuse `INCLUDE`, so the statement would fail at migrate.
    m in ("btree", "gist", "spgist") || throw(ModelDefinitionError(
      "Index method \"$(m)\" does not support include; only \"btree\", \"gist\" and \"spgist\" do"))
    length(unique(inc)) == length(inc) || throw(ModelDefinitionError("Index include has duplicate fields: $(inc)"))
    both = intersect(inc, cols)
    isempty(both) || throw(ModelDefinitionError(
      "Index include repeats the key field(s) $(both); a field is either part of the key or included, not both"))
    # Django's rule: a derived name could not say which columns are carried.
    name === nothing && throw(ModelDefinitionError("Index with include = $(Tuple(inc)) needs an explicit name="))
  end
  return Index(cols, name === nothing ? nothing : String(name), m, descending, ocs, exprs, cond, inc)
end

# `include =`: field names, a lone name being one entry rather than its characters. `nothing` and an
# empty collection both mean no payload.
_index_include_fields(::Nothing)::Vector{String} = String[]
_index_include_fields(f::Union{AbstractString, Symbol})::Vector{String} = _index_include_fields((f,))
function _index_include_fields(f)::Vector{String}
  applicable(iterate, f) || throw(ModelDefinitionError(
    "Index include must be a field name or a tuple or vector of them, got $(typeof(f))"))
  out = _normalize_constraint_fields(f, "Index include")
  any(isempty, out) && throw(ModelDefinitionError("Index include names a blank field"))
  return out
end

"""
    search_vector_expression(columns...; config = nothing, weight = nothing, form = :lookup) -> String

The `to_tsvector(…)` text a full-text query renders, for a GIN index to be declared on (PostgreSQL
only). PostgreSQL uses an expression index only when the query's expression is the index's, so write
the index with this rather than by hand: the text comes from the same function the query is rendered
with, and a config the query would refuse is refused here.

| Query | Index expression |
|---|---|
| `"surname__@search" => SearchQuery(…; config = "simple")` | `search_vector_expression("surname"; config = "simple")` |
| `"doc__@search"` on `"doc" => SearchVector("forename", "surname"; config = "simple")` | `search_vector_expression("forename", "surname"; config = "simple")` |
| the same, with `SearchVector(…; weight = "A")` | `search_vector_expression(…; config = "simple", weight = "A")` |
| `"doc__@search"` on `"doc" => SearchVector("surname"; config = "simple")` | `search_vector_expression("surname"; config = "simple", form = :vector)` |

One column without a weight has two expressions, and `form` names the query the index serves:
`:lookup` (the default) is the `@search` lookup's, `to_tsvector('simple'::regconfig, "surname")`, and
`:vector` is a `SearchVector`'s, `to_tsvector('simple'::regconfig, COALESCE(("surname")::text, ''))`.
They differ on NULL: the lookup's is NULL for a NULL column, `SearchVector`'s is an empty document.
Several columns, or a weight, have only `SearchVector`'s expression, so both forms give it: each
column cast to text, `COALESCE`d and joined by a space, inside `setweight(…, 'A')` when there is a
weight. The
`config` must be the query's: `SearchQuery`'s, for the lookup. It is required: a query with no config
uses the server's `default_text_search_config`, and PostgreSQL only indexes the two-argument
`to_tsvector`, so there is no index to declare for it.

`columns` are database column names (a field's `db_column` where it sets one), written bare; each is
quoted in the result. A column that is not an identifier, no `config`, or a `form` other than
`:lookup` or `:vector` raises `ModelDefinitionError`, and a config that is not a name or a weight other than `"A"` to `"D"` raises
`InvalidValueError`.

```julia
Driver::Models.ModelType = Models.Model("driver",
  driverid = Models.IDField(),
  forename = Models.CharField(max_length = 255),
  surname  = Models.CharField(max_length = 255),
  indexes = [
    Models.Index(expressions = (Models.search_vector_expression("surname"; config = "simple"),),
                 method = "gin", name = "driver_surname_tsv"),
  ],
)
```
"""
function search_vector_expression(columns::AbstractString...; config = nothing, weight = nothing,
                                  form = :lookup)::String
  isempty(columns) && throw(ModelDefinitionError("search_vector_expression takes at least one column (#1021)."))
  form in (:lookup, :vector) || throw(ModelDefinitionError(
    "search_vector_expression's form is :lookup (the @search lookup's expression) or :vector (a " *
    "SearchVector's); got $(repr(form)) (#1032)."))
  # One-argument `to_tsvector` reads a server setting, so it is not IMMUTABLE and `CREATE INDEX` refuses
  # it at migrate time. Refused here, where the declaration is, rather than there.
  config === nothing && throw(ModelDefinitionError(
    "search_vector_expression needs the query's config, such as config = \"simple\": PostgreSQL cannot " *
    "index to_tsvector without one, because its result then depends on a server setting (#1021)."))
  for c in columns
    occursin(_SEARCH_COLUMN_RE, c) || throw(ModelDefinitionError(
      "search_vector_expression takes database column names (letters, digits and underscores); got " *
      "$(repr(c)) (#1021)."))
  end
  quoted = ["\"$(c)\"" for c in columns]
  # The lookup has one column and no weight, so any other shape is always SearchVector's document.
  # `form = :vector` asks for that document for the one shape where the two differ (#1032).
  lookup = form === :lookup && length(quoted) == 1 && weight === nothing
  document = lookup ? ts_lookup_document_sql(only(quoted), config) : ts_vector_document_sql(quoted, config)
  return ts_weighted_sql(document, weight)
end
search_vector_expression(columns...; kwargs...) = throw(ModelDefinitionError(
  "search_vector_expression takes database column names as strings (#1021)."))

# A column `search_vector_expression` quotes: an identifier, never anything it would have to escape.
const _SEARCH_COLUMN_RE = r"\A[A-Za-z_][A-Za-z0-9_]*\z"

# A bare column name, plain or double-quoted, and nothing else — see the constructor's refusal above.
const _BARE_COLUMN_RE = r"^(?:[A-Za-z_][A-Za-z0-9_\$]*|\"(?:[^\"]|\"\")+\")$"

# `expressions =`: a lone string is one expression, not its characters. Each must be well-formed SQL
# by `is_valid_db_default_sql` — which refuses a top-level `,`, so an entry is exactly ONE index
# member, and a comment or a `;` that would change the statement it is rendered into.
_index_sql_texts(::Nothing, label::AbstractString = "Index")::Vector{String} = String[]
_index_sql_texts(e::AbstractString, label::AbstractString = "Index")::Vector{String} = _index_sql_texts((e,), label)
function _index_sql_texts(es, label::AbstractString = "Index")::Vector{String}
  applicable(iterate, es) || throw(ModelDefinitionError(
    "$(label) expressions must be a tuple or vector of SQL strings, got $(typeof(es))"))
  out = String[]
  for e in es
    e isa AbstractString || throw(ModelDefinitionError(
      "$(label) expressions must be SQL strings, got $(typeof(e)): $(repr(e))"))
    _check_index_sql(e, "expression", label)
    push!(out, String(strip(e)))
  end
  isempty(out) && throw(ModelDefinitionError("$(label) expressions must name at least one expression"))
  return out
end

_index_condition(::Nothing, label::AbstractString = "Index") = nothing
function _index_condition(c, label::AbstractString = "Index")
  c isa AbstractString || throw(ModelDefinitionError(
    "$(label) condition must be an SQL string, got $(typeof(c)): $(repr(c))"))
  _check_index_sql(c, "condition", label)
  return String(strip(c))
end

function _check_index_sql(sql::AbstractString, what::AbstractString, label::AbstractString = "Index")
  isempty(strip(sql)) && throw(ModelDefinitionError("$(label) $(what) must not be blank"))
  is_valid_db_default_sql(sql) || throw(ModelDefinitionError(
    "$(label) $(what) is not well-formed SQL: $(repr(String(sql))). It must not contain a `--` or " *
    "`/*` comment, an unterminated quote, a `;` or `,` outside parentheses, an `E'…'` string, a " *
    "backslash right before a quote, a dollar quote or a backtick — each would " *
    "silently change the CREATE INDEX it is rendered into" *
    (what == "expression" ? "; give each index member as its own entry" : "")))
  return nothing
end

# `opclasses = nothing` means every column's default class; otherwise one entry per field, each
# `nothing` (the default class) or an operator-class name matching `INDEX_OPCLASS_RE`. A lone string
# is one entry, not its characters.
_index_opclasses(::Nothing, n::Int) = Union{String, Nothing}[nothing for _ in 1:n]
_index_opclasses(o::Union{AbstractString, Symbol}, n::Int) = _index_opclasses((o,), n)
function _index_opclasses(o, n::Int)
  applicable(iterate, o) || throw(ModelDefinitionError(
    "Index opclasses must be a tuple or vector with one entry per field, got $(typeof(o))"))
  out = Union{String, Nothing}[]
  for x in o
    if x === nothing
      push!(out, nothing)
    elseif x isa Union{AbstractString, Symbol} && occursin(INDEX_OPCLASS_RE, String(x))
      push!(out, String(x))
    else
      throw(ModelDefinitionError(
        "Index opclass $(repr(x)) is not an operator class name: use a lower-case, unqualified " *
        "identifier such as \"jsonb_path_ops\", or nothing for the column's default class"))
    end
  end
  length(out) == n || throw(ModelDefinitionError(
    "Index opclasses has $(length(out)) entries for $(n) field(s); give one per field, " *
    "nothing for a column that keeps its default class"))
  return out
end

"""
    _index_is_advanced(ix::Index) -> Bool

Whether `ix` is more than a plain composite: another access method, a descending column, an
explicit operator class, an expression or a condition. An advanced index is owned through the
`pormg:index` marker rather than by the models file alone (#29).
"""
_index_is_advanced(ix::Index)::Bool =
  ix.method != "btree" || any(ix.descending) || any(!isnothing, ix.opclasses) || _index_holds_text(ix) || !isempty(ix.include)

# Whether `ix`'s definition holds SQL text — a functional or a partial index (#29 part 2). Such an
# index is owned through the hashed marker `pormg:index:<hash>`.
_index_holds_text(ix::Index)::Bool = !isempty(ix.expressions) || ix.condition !== nothing

# Everything that makes an `Index` the index it is, except its name — two declarations with equal
# shapes create the same index. The Django importer collapses duplicates on it.
_index_shape(ix::Index) = (ix.fields, ix.descending, ix.method, ix.opclasses, ix.expressions, ix.condition, ix.include)

# What an `Index` indexes, for a message: its fields, or its expressions.
_index_label(ix::Index)::String = isempty(ix.expressions) ? "($(join(ix.fields, ", ")))" :
                                                            "expressions ($(join(ix.expressions, ", ")))"

# `ix` under another name, every other attribute kept. Through the keyword constructor, so a name an
# `opclasses` or an expression index cannot lose is refused rather than silently dropped.
function _index_renamed(ix::Index, name::Union{AbstractString, Nothing})::Index
  isempty(ix.expressions) || return Index(expressions = ix.expressions, condition = ix.condition,
                                          name = name, method = ix.method, include = ix.include)
  return Index(fields = String[d ? "-" * f : f for (f, d) in zip(ix.fields, ix.descending)],
               name = name, method = ix.method, opclasses = ix.opclasses, condition = ix.condition, include = ix.include)
end

# Coerce the `indexes=` argument (a single Index, an iterable of them, or nothing) into a
# concrete Vector. Anything that is not an Index is an error — which is also what a consuming app
# that declared a COLUMN named `indexes` now hits, loudly, instead of having its field silently
# swallowed by the option peel (see MODEL_OPTION_KWARGS in src/constants.jl).
_as_index_vector(::Nothing)::Vector{Index} = Index[]
_as_index_vector(i::Index)::Vector{Index} = Index[i]
function _as_index_vector(is)::Vector{Index}
  out = Index[]
  # A non-iterable value is the `indexes = Models.CharField()` case — a column named `indexes`,
  # which the option peel swallowed. Without this the loop below raises a bare
  # `MethodError: no method matching iterate(::sCharField)`, which names neither the option nor the
  # fix. Same shape as `_as_constraint_vector`'s guard.
  applicable(iterate, is) || throw(ModelDefinitionError(
    "`indexes` must be an Index or a collection of them, got $(typeof(is)). " *
    "`indexes` is a model-level option, so a COLUMN of that name must be pinned with " *
    "db_column: other_name = Models.CharField(db_column = \"indexes\")"))
  for i in is
    i isa Index ||
      throw(ModelDefinitionError("`indexes` must contain Index objects, got $(typeof(i))"))
    push!(out, i)
  end
  return out
end

# Validate declared Indexes against the built model and store them in `cache`, exactly as
# `_apply_unique_constraints!` does one section up.
#
# The slot is `composite_indexes`, NOT `index`: `cache.index` is introspection's physical-column ⇒
# index-name map for per-field `db_index` (#325), an unrelated shape.
function _apply_indexes!(model::ModelType, indexes)::ModelType
  list = _as_index_vector(indexes)
  isempty(list) && return model
  seen_names = Set{String}()
  for ix in list
    for fname in Iterators.flatten((ix.fields, ix.include))
      haskey(model.fields, fname) || throw(ModelDefinitionError(
        "Index references unknown field '$(fname)' on model '$(model.name)'. " *
        "Declared fields: $(sort(collect(keys(model.fields))))"))
      is_many_to_many_field(model.fields[fname]) && throw(ModelDefinitionError(
        "Index field '$(fname)' on model '$(model.name)' is a ManyToManyField; " *
        "an index must reference concrete columns"))
    end
    # Two indexes sharing an explicit name collide into one index (the plan keys on the name);
    # reject it here for a clear, early error instead of a silent drop at planning time.
    if ix.name !== nothing
      ix.name in seen_names && throw(ModelDefinitionError(
        "Duplicate Index name '$(ix.name)' on model '$(model.name)'; " *
        "index names must be unique within a model"))
      push!(seen_names, ix.name)
    end
  end
  model.cache.composite_indexes = list
  return model
end

# A generated column's sources are other columns of its own model (#1032). PostgreSQL resolves the
# names when the column is created, so a typo would otherwise surface as a failed `migrate`, after
# the plan was written and reviewed. A source must be a concrete column, not the column itself, and
# not another generated column, which PostgreSQL refuses outright. Matched by PHYSICAL column, the
# name `generated_from` takes, as `search_vector_expression`'s columns are.
#
# Only on the declaration paths (the keyword `Model` forms and `add_field!`): the `Dict` forms are how
# `inspectdb` and the Django importer build a model from names read out of a catalog, the #317 split.
function _validate_generated_fields!(model::ModelType)::ModelType
  for (name, field) in model.fields
    _validate_generated_field(model.name, name, field, pairs(model.fields))
  end
  return model
end

function _validate_generated_field(model_name, name::AbstractString, field::PormGField, fields)::Nothing
  is_generated_field(field) || return nothing
  own = field_db_column(field, name)
  columns = Dict{String, PormGField}()
  for (other, f) in fields
    is_many_to_many_field(f) && continue
    columns[field_db_column(f, other)] = f
  end
  label = isempty(model_name) ? "'$(name)'" : "'$(model_name).$(name)'"
  for source in field.generated_from
    source == own && throw(ModelDefinitionError(
      "Generated column $(label) cannot be generated from itself (#1032)."))
    haskey(columns, source) || throw(ModelDefinitionError(
      "Generated column $(label) names '$(source)' in generated_from, which is not a column of its " *
      "model. generated_from takes database column names (a field's db_column where it sets one); " *
      "the model's columns are $(sort(collect(keys(columns)))) (#1032)."))
    is_generated_field(columns[source]) && throw(ModelDefinitionError(
      "Generated column $(label) names '$(source)' in generated_from, which is generated too: " *
      "PostgreSQL computes a generated column only from ordinary ones (#1032)."))
  end
  return nothing
end

# Store an explicit physical table name override (#59). Mirrors db_column's precedent
# (field_db_column, below): type-check + empty-string-as-unset only, no identifier-shape
# validation, no forced case fold — the whole point is to carry an arbitrary legacy spelling
# (including mixed case) through DDL/queries/migrations verbatim. `nothing` (the default) is a
# no-op, so a model that never sets `db_table` behaves exactly as before this option existed.
function _apply_db_table!(model::ModelType, db_table)::ModelType
  db_table === nothing && return model
  db_table isa AbstractString || throw(ModelDefinitionError(
    "The 'db_table' option on model '$(model.name)' must be a String or nothing, got $(typeof(db_table))"))
  isempty(db_table) && return model
  model.db_table = String(db_table)
  return model
end

# Store the `managed` option (#741). Only a `Bool` is accepted — a truthy stand-in such as `0` or
# `"false"` would read as the opposite of what was meant, and the cost of that mistake is the
# migration planner dropping or rebuilding a table another system owns. `nothing` (the default) is a
# no-op, so a model that never sets it stays managed.
function _apply_managed!(model::ModelType, managed)::ModelType
  managed === nothing && return model
  managed isa Bool || throw(ModelDefinitionError(
    "The 'managed' option on model '$(model.name)' must be true or false, got $(typeof(managed)). " *
    "A column named `managed` is declared with db_column: " *
    "`is_managed = Models.BooleanField(db_column = \"managed\")`."))
  model.managed = managed
  return model
end

#═══════════════════════════════════════════════════════════════════════════════
# SECTION: Model Constructors
#═══════════════════════════════════════════════════════════════════════════════
"""
    Model(; constraints = nothing, db_table = nothing, indexes = nothing, managed = nothing, fields...)
    Model(name; constraints = nothing, db_table = nothing, indexes = nothing, managed = nothing, fields...)

Define a model — one database table, described by its fields. Returns a `ModelType`: the object the
query builder starts from, as in `M.Driver.objects`.

Every keyword other than `constraints`/`db_table`/`indexes` declares a field: `field_name = FieldType(...)`,
where the field types are the constructors in this module ([`IDField`](@ref), [`CharField`](@ref),
[`ForeignKey`](@ref), …). Declaring a keyword whose value is not a field raises
`ModelDefinitionError` — see the note below, which is the usual reason that happens.

The **table name** comes from the positional string when given, and otherwise from the Julia binding
the model is assigned to, filled in when [`set_models`](@ref) (or `@import_models`) registers the
module. Both forms are idiomatic and `Race = Model(...)` and `Race = Model("race", ...)` name the
same table, because a binding-derived name is lowercased as it is filled in. Reach for the
positional form when the binding name is not the table name you want — and `db_table` (below) when
even that isn't enough, because the physical table isn't a valid PormG model name at all.

!!! warning "A positional name must be lowercase and may not start with '_'"
    `Model("Driver_Profile", …)` raises `ModelDefinitionError`. A positional name is stored
    **verbatim**, and the two groups of consumers disagree about case: `makemigrations` lowercases it
    into the DDL, while the query builder quotes it as declared. Left unchecked, that model migrated
    a table named `driver_profile` and then addressed `"Driver_Profile"` in every
    `SELECT`/`INSERT`/`UPDATE` — a table that does not exist on a backend where a quoted identifier
    is case-sensitive, as it is on PostgreSQL. Rejecting the name at declaration (#300) turns that
    silent production failure into an error you get at load time.

    `Model("_order", …)` raises the same error, for the same reason: a model name is a lowercase
    **logical** identifier, and an underscore-prefixed name is not a shape PormG generates. (It
    arrived as #306, when `format_model_name` stripped a leading underscore for a foreign key's
    `REFERENCES` target while `create_table` wrote the stored name as-is, so the model created
    `_order` and referenced `order`. #317 retired that strip, so the split is gone and the rejection
    is now convention rather than a bug guard.)

    Mapping a model to a fixed table whose name those rules reject — arbitrary case, a leading
    underscore — is `db_table` (below). The positional name stays the lowercase logical identifier
    either way.

**Field names keep the case you declare** and are case-sensitive in queries, so a legacy `driverId`
column is addressed as `driverId`. A name containing `__` is rejected, since that is the lookup
separator, and so is a name starting with `_`:

```julia
Models.Model("lap", _end = Models.DateTimeField())
# ModelDefinitionError: The field name '_end' … starts with '_'. …
```

That leading underscore used to be an escape hatch PormG silently stripped — `_end = CharField()`
declared the column `end` — for a column whose name Julia will not accept as a keyword argument.
Retired in #317: `db_column` (#50) says the same thing explicitly, and composes with `db_table`.

```julia
end_ = Models.DateTimeField(db_column = "end")   # field `end_` → column "end"
id2  = Models.CharField(db_column = "_id")       # field `id2`  → column "_id"
```

Julia's own `var"…"` syntax also works for a plain field name — `var"end" = CharField()` declares
the field `end` directly — but it does **not** escape a *model-option* collision (see the warning
below), so `db_column` is the spelling that covers every case.

A `ManyToManyField` is stored on the model but owns no column of its own, so it is absent from
`field_names` and from the created table.

`constraints` takes [`UniqueConstraint`](@ref) objects — one, or a collection — for uniqueness
spanning more than one column, and [`CheckConstraint`](@ref) objects for table-level `CHECK`s (#742),
in one list. `db_table` (#59) pins an explicit physical table name, **preserved
verbatim** — no case fold, no validation beyond "is it a non-empty String" — overriding the name
otherwise derived from the positional argument or the binding. It is authoritative everywhere a table
identifier is rendered: DDL, `SELECT`/`INSERT`/`UPDATE`/`DELETE`, `JOIN`, foreign-key `REFERENCES`
targets, and migration diffing. Unset (the default), a model behaves exactly as it did before this
option existed. This is the table-level sibling of [`CharField`](@ref)'s `db_column` (#50):

```julia
# The logical name stays lowercase; db_table carries the exact legacy spelling.
DriverRaces::Models.ModelType = Models.Model("driver_races", db_table = "Driver_Races_Legacy",
  id = Models.IDField(),
)
```

`indexes` (#347) takes [`Index`](@ref) objects — one, or a collection — for a read-performance index
spanning more than one column, Django's `Meta.indexes`, or one with a descending column, a PostgreSQL
access method or operator classes (#29). A plain single-column index stays the field option
`db_index = true`.

`managed = false` (#741) marks a model PormG **queries but never migrates** — a view, or a table
another system owns — Django's `Meta.managed`. The migration planner never creates, alters, renames
or drops its table, and never offers it as a rename candidate; queries, joins and `__` traversal work
exactly as for any other model. A foreign key from a managed model to an unmanaged one must say
`db_constraint = false`, because the target may be a view and a view cannot be referenced:

```julia
DriverStandingsV::Models.ModelType = Models.Model("driver_standings_v"; managed = false,
  driverstandingsid = Models.IDField(),
  driverid = Models.ForeignKey(Driver, pk_field = "driverid", db_constraint = false),
  points   = Models.FloatField(),
)
```

`constraints`, `db_table`, `indexes` and `managed` are the **only** model-level options.

!!! warning "`constraints`, `db_table`, `indexes` and `managed` are not field names"
    All four are peeled off before the field keywords, so `db_table = CharField()` declares the
    *option* (and raises, since a field is not a String) rather than a column called `db_table`. To
    declare a column with one of those names, pin it with `db_column`:

    ```julia
    table_kind = Models.CharField(db_column = "db_table")
    ```

    `var"db_table" = CharField()` does **not** help: it parses to the keyword-argument name
    `:db_table`, and the peel keys on that name however it was spelled. `db_column` is the only
    spelling that genuinely declares the column. A *table* named `db_table` needs nothing special —
    `Model("db_table", …)` is fine.

!!! note "PormG has no Django `Meta` block"
    There is no model-level `ordering` or `verbose_name` — `db_table` (above) is the one model-level
    physical-naming option. Any other keyword is read as a field declaration and raises:

    ```julia
    Models.Model("race", ordering = ["-year"], raceid = Models.IDField())
    # ModelDefinitionError: All fields must be of type PormGField, exemple: …
    ```

    Instead: order at query time with `order_by()` — there is no per-model default sort; and set
    `verbose_name` per field, where it is accepted, rather than per model.

# Examples
```julia
Circuit::Models.ModelType = Models.Model(                       # table `circuit`, inferred from the binding
  circuitid = Models.IDField(),
  name      = Models.CharField(max_length = 100),
  country   = Models.CharField(max_length = 50),
)

Race::Models.ModelType = Models.Model(
  raceid    = Models.IDField(),
  year      = Models.IntegerField(),
  round     = Models.IntegerField(),
  circuitid = Models.ForeignKey(Circuit, pk_field = "circuitid", on_delete = "CASCADE"),
  date      = Models.DateField(),
  time      = Models.TimeField(null = true),
  constraints = [                             # no two races share a (year, round)
    Models.UniqueConstraint(fields = ("year", "round"), name = "race_year_round_uniq"),
  ],
)

Lap_times::Models.ModelType = Models.Model(
  raceid   = Models.ForeignKey(Race, pk_field = "raceid", on_delete = "CASCADE"),
  driverid = Models.ForeignKey(Driver, pk_field = "driverid", on_delete = "RESTRICT"),
  lap      = Models.IntegerField(),
  position = Models.IntegerField(),
  indexes = [                                 # many rows per (race, lap) — an index, not a rule
    Models.Index(fields = ("raceid", "lap"), name = "lap_times_race_lap_idx"),
  ],
)

# Porting a legacy schema PormG doesn't control: the live table is `Constructor_Standings`.
ConstructorStandings::Models.ModelType = Models.Model("constructor_standings",
  db_table = "Constructor_Standings",
  id = Models.IDField(),
)
```

See also [`set_models`](@ref), [`UniqueConstraint`](@ref), [`Index`](@ref), [`ForeignKey`](@ref).
"""
function Model(name::AbstractString; constraints = nothing, db_table = nothing, indexes = nothing, managed = nothing, fields...)
  # #612: the no-fields guard lives HERE, not on its own method. It used to be
  # `Model(name::String)`, which meant a `SubString` or `LazyString` name — the spelling a web layer
  # or a `split` hands you — missed it entirely, fell through to this method with an empty keyword
  # slurp, and silently built a fieldless model instead of reporting the mistake.
  #
  # It cannot be fixed by widening that method to `::AbstractString`: Julia identifies a method by
  # its POSITIONAL signature and keywords are not part of it, so `Model(name::AbstractString)` would
  # REDEFINE this one rather than sit beside it. Moving the check inward is the only shape that
  # works, and it also closes the arity the old guard never covered — `Model("x", db_table = "t")`
  # with no fields was fieldless-and-silent for a `String` too.
  #
  # Only this path. The `Dict`/`NTuple` methods below are how introspection, the Django importer and
  # the no-positional `Model(; fields...)` form build a model, and an empty field set is meaningful
  # to none of them the way it is wrong here.
  if isempty(fields)
    example_usage = "\e[32musers = Models.PormGModel(\"users\", name = Models.CharField(), age = Models.IntegerField())\e[0m"
    throw(ModelDefinitionError("You need to add fields to the model, example: $example_usage"))
  end
  # Peel `constraints`/`db_table`/`indexes`/`managed` off BEFORE the `fields...` slurp — otherwise any
  # of them would flow into the `NTuple{Pair{Symbol}}` method below and trip its `isa PormGField`
  # check (#19, #347, #741).
  # Generated model files (Model_to_str) reload through this kwargs form, so this is the
  # round-trip seam.
  model = Model(name, Tuple(pairs(fields)))
  model = _apply_db_table!(model, db_table)
  model = _apply_managed!(model, managed)
  model = _apply_unique_constraints!(model, constraints)
  model = _apply_check_constraints!(model, constraints)
  _validate_generated_fields!(model)
  return _apply_indexes!(model, indexes)
end

# Constructor a function that adds a field to the model the number of fields is not limited to the number of fields, the fields are added to the fields dictionary but the name of the field is the key
function Model(name::AbstractString, fields::NTuple{N, <:Pair{Symbol}}) where N
  # #300. An EMPTY name is the no-positional form: `set_models` (or the migration loader) fills it
  # from the Julia binding later, lowercasing through `format_model_name`, so there is nothing to
  # check here. A non-empty name came from the user positionally and is never normalized anywhere —
  # this is its only gate. Checked before the field loop so a bad name reports before field errors.
  #
  # Deliberately NOT on the two `Dict`-taking `Model` methods below: those are how `inspectdb`
  # introspection and the Django importer build a model from a name they read out of a live database
  # or a Python class, where mixed case is legitimate and must pass through untouched. The same
  # split applies to the FIELD-name guard on the loop below (#317).
  isempty(name) || _validate_positional_model_name(name)
  # Ordered: `pairs` over the kwargs NamedTuple yields them in the order the user wrote them, and
  # that is the order the columns must be created in (#544).
  fields_dict = OrderedCollections.OrderedDict{String, AnyField}()
  field_names::Vector{String} = []
  for (field_name, field) in pairs(fields)
    # This is the KWARGS declaration path — the only place a field name is a Julia identifier the
    # user typed, and therefore the only place the retired leading-underscore hatch could have been
    # meant (#317). Checked before the `isa PormGField` test so a bad NAME reports before a bad
    # value, matching the positional-name gate above.
    field_name = field[1] |> String
    _validate_declared_field_name(field_name, name)
    field_name = format_fild_name(field_name)
    if !(field[2] isa PormGField)
      throw(ModelDefinitionError("All fields must be of type PormGField, exemple: users = Models.PormGModel(\"users\", name = Models.CharField(), age = Models.IntegerField())"))
    end
    fields_dict[field_name] = _closed_field(name, field_name, field[2])   # #1604
    !is_many_to_many_field(field[2]) && push!(field_names, field_name)
  end
  # println(fields_dict)
  # #612: `String(name)`, so the stored name is never a view. This is the seam BOTH user-facing
  # forms funnel through — the kwargs `Model(name; fields...)` builds its tuple and lands here. (The
  # slot was `AbstractString`, so an unconverted `SubString` was retained for the model's whole
  # process lifetime along with its entire parent buffer; it is `String` since #1604.) Measured: a name sliced out
  # of a 143-character request string kept all 143. The `Dict` methods below are deliberately left
  # alone; their names come from a live catalog or a Python class, not from a request.
  return ModelType(name=String(name), fields=fields_dict, field_names=field_names)
end
# `inspectdb` path. No name normalization or validation at all (#317): the keys ARE live column names,
# and `field_names` must agree with them key-for-key. It previously ran `format_fild_name` here while
# storing `dict` verbatim, so a `_end` column registered `fields["_end"]` alongside
# `field_names == ["end"]` — a split — and an `a__b` column aborted the whole import from inside this
# loop, before `Model_to_str` ever got a chance to render it.
#
# Widened from `Dict` to `AbstractDict` for #544. `ModelType.fields` is an `OrderedDict` now, and a
# caller that already knows the physical column order — both introspection readers do — must be able
# to hand that order over instead of having it dropped on the way in. A plain `Dict` still works and
# behaves exactly as it did: there is simply no order in it to preserve.
function Model(name::AbstractString, dict::AbstractDict{String, <:PormGField})
  fields = _closed_fields(name, dict)   # #1604: the closed field set, in the dict's order
  field_names::Vector{String} = []
  for (field_name, field) in pairs(fields)
    !is_many_to_many_field(field) && push!(field_names, field_name)
  end
  return ModelType(name=String(name), fields=fields, field_names=field_names)
end
# Django-importer path. Same exemption as the `Dict{String,…}` method above (#317) — the keys are
# Python class attributes read from a live model; a Django `_foo = models.CharField()` used to import
# as the column `foo`, which was simply wrong.
function Model(name::AbstractString, fields::Dict{Symbol, Any})
  # Ordered to satisfy `ModelType.fields` (#544). The SOURCE here is a plain `Dict`, so there is no
  # declaration order left to recover — this preserves whatever order the caller's Dict iterates in
  # rather than inventing one.
  fields_dict = OrderedCollections.OrderedDict{String, AnyField}()
  field_names::Vector{String} = []
  for (field_name, field) in pairs(fields)
    @pormg_debug false
    field_name = field_name |> String
    if !(field isa PormGField)
      throw(ModelDefinitionError("All fields must be of type PormGField, exemple: users = Models.PormGModel(\"users\", name = Models.CharField(), age = Models.IntegerField())"))
    end
    fields_dict[field_name] = _closed_field(name, field_name, field)
    !is_many_to_many_field(field) && push!(field_names, field_name)
  end
  return ModelType(name=String(name), fields=fields_dict, field_names=field_names)
end
function Model(; constraints = nothing, db_table = nothing, indexes = nothing, managed = nothing, fields...)
  # No-positional-name form (the idiomatic style — the table name is inferred from the binding
  # via set_models). `constraints=`/`db_table=`/`indexes=`/`managed=` must work here too, so peel them
  # before the `fields...` slurp exactly like the named form above.
  model = Model("", Tuple(pairs(fields)))
  model = _apply_db_table!(model, db_table)
  model = _apply_managed!(model, managed)
  model = _apply_unique_constraints!(model, constraints)
  model = _apply_check_constraints!(model, constraints)
  _validate_generated_fields!(model)
  return _apply_indexes!(model, indexes)
end

"""
    add_field!(model::PormGModel, field_name::Union{String, Symbol}, field::PormGField)

Dynamically adds a field to an existing model. If the field is a ManyToManyField,
it also registers reverse accessors and caches join metadata (requires the model to
be initialized via `set_models()` / `@import_models` with a configured connection).

`field_name` follows the same rules as a field declared in a `Model(...)` call: `__` and `@` are
rejected, and a **leading underscore** raises [`ModelDefinitionError`](@ref) (#317) — pass
`db_column` on the field to target a column whose name is a Julia keyword or literally begins with
an underscore.
"""
function add_field!(model::PormGModel, field_name::Union{String, Symbol}, field::PormGField)
  # A DECLARATION path, not a reference: this is public API that takes a name the user wrote, so it
  # gets the same leading-underscore guard as the kwargs constructor (#317). Without it,
  # `add_field!(m, :_end, f)` would silently flip from the column `end` to the column `_end`.
  field_name = field_name isa Symbol ? String(field_name) : String(field_name)
  _validate_declared_field_name(field_name, model.name)
  field_name = format_fild_name(field_name)

  if is_many_to_many_field(field)
    ensure_model_initialized(model)
    if model._module === nothing
      throw(ModelDefinitionError(
        "ManyToManyField $(model.name).$(field_name) requires the model to be registered via " *
        "set_models() or @import_models before add_field! can register reverse accessors."
      ))
    end
    if model.connect_key === nothing || !haskey(config, model.connect_key)
      throw(ModelDefinitionError(
        "ManyToManyField $(model.name).$(field_name) requires a database connection. " *
        "Call set_models() with a configured connection before add_field!."
      ))
    end
    model.fields[field_name] = _closed_field(model.name, field_name, field)   # #1604
    # #396: `add_field!` cannot see the group `set_models` pre-scans, so it counts what the model
    # holds RIGHT NOW — the new field included, since it was inserted on the line above. Resolved
    # leniently: an unrelated unresolvable foreign key must not abort adding a field.
    #
    # Accessors already installed for the siblings are NOT re-derived. A runtime addition cannot
    # rename a name that is already in use somewhere, so a group may sit mixed — one member on the
    # bare model name, the new one suffixed — until the next `set_models`, which rebuilds
    # `related_objects` from scratch and normalizes the whole group.
    settings = config[model.connect_key]
    related_model = _declared_target(model._module, field.to, model, field_name, "ManyToManyField")
    _, counts = _collect_relation_targets(model, model._module; strict = false)
    accessor = _reverse_accessor_for(model, get_model_name(model, settings)::Symbol, field_name,
                                     field, related_model, counts)
    _register_many_to_many_relation!(model._module, settings, model, field_name, field;
                                     related_model = related_model, reverse_accessor = accessor)
    return nothing
  end

  # Checked before the field is inserted, so a refused one leaves the model as it was.
  _validate_generated_field(model.name, field_name, field,
                            Iterators.flatten((pairs(model.fields), (field_name => field,))))
  model.fields[field_name] = _closed_field(model.name, field_name, field)   # #1604
  push!(model.field_names, field_name)
  return nothing
end

#═══════════════════════════════════════════════════════════════════════════════
# SECTION: Serialization
#═══════════════════════════════════════════════════════════════════════════════

"""
Converts a model object to a string representation to create the model.

This function is a pure renderer: everything it emits is derived from `model` alone. It takes **no**
connection `Settings` (#346). It used to, for one reason — a `django_prefix` was composed into
`db_table` here (#345) — and that could not survive multi-app import, where the app label is per
model and one `Settings` field cannot hold three of them. The Django importer now applies the
physical table with `_apply_db_table!` before calling this, so there is exactly one place that
derives `<app label>_<class>` instead of two that had to agree.

# Arguments
    Model_to_str(model::Union{ModelType, PormGModel}; contants_julia::Vector{String}=reserved_words, name_is_physical_table::Bool=false, taken_bindings::Set{String}=Set{String}(), taken_names::Set{String}=Set{String}(), binding::Union{String, Nothing}=nothing, omit_derived_name::Bool=false)::String
- `model::Union{ModelType, PormGModel}`: The model object to convert.
- `contants_julia::Vector{String}=reserved_words`: identifiers the *generated* field name must avoid —
  the words that cannot be a Julia keyword-argument name. A column named after one of them (or after a
  model option, or otherwise not a legal identifier) is emitted under a sanitized name with the real
  column pinned as `db_column` (#317).
- `name_is_physical_table::Bool=false`: whether `model.name` is a **live table name** rather than a
  logical identifier. `true` for database introspection (`inspectdb`), where a name that is not
  already lowercase must be pinned as `db_table` so the generated declaration addresses the table it
  was read from (#59) — the positional slot is lowercased and would otherwise name a different table.
  `false` for the Django importer, whose `model.name` is a **Python class name**: there the physical
  table genuinely is the lowercased form, and pinning the class spelling would invent a table that
  does not exist. The two are indistinguishable from the name alone, so the caller states which it has.
- `taken_bindings::Set{String}=Set{String}()`: Julia bindings already claimed elsewhere in the SAME
  generated file (#338) — mutated in place: this call's resolved binding is added before returning.
  Two tables whose names would otherwise render the same binding (e.g. `driver profile` and
  `driver_profile`) get the second suffixed with a digit instead of silently shadowing the first at
  `include` time. A caller rendering more than one model into one file must share ONE set across every
  call; the default fresh set reproduces the old, uncollision-checked behavior for a single call.
  (Named `taken_bindings`, not `taken` — the latter is already a local inside this function for
  per-field identifier dedup; a same-named kwarg would silently shadow it.)
- `taken_names::Set{String}=Set{String}()`: same idea, for the positional name (the first string
  argument to `Model(...)`) rather than the binding. When dedup changes the name AND nothing already
  pins `db_table`, the pre-dedup name is pinned as `db_table` so the model still addresses the right
  table — see the implementation comment at the positional-name computation below.
- `binding::Union{String, Nothing}=nothing`: the Julia binding to emit, when the caller already knows
  it (#360). `nothing` (the default) derives it from `model.name` as before. The inspectdb importers
  pass one because they must resolve every model's FINAL binding *before* rendering the first model,
  to rewrite each `ForeignKey`'s `.to` to it — `_resolve_target_model` resolves `.to` by binding
  lookup alone, so a `.to` naming a pre-dedup spelling silently reaches the wrong sibling. Supplying
  it keeps that a SINGLE derivation; `taken_bindings` still applies as a collision backstop.
- `omit_derived_name::Bool=false`: emit the no-name form `Binding = Models.Model(db_table = …, …)`
  when the positional name is exactly what registration derives from the binding
  (`format_model_name(binding)`), keeping it whenever the two differ (a deduplicated name or
  binding, a stripped leading underscore), for any name that starts with `_` even when they agree,
  and in the commented-out stub (#1043). The loaded model
  is identical either way. `true` for the Django importer, whose file is regenerated from
  `models.py` rather than edited; `false` (the default) for `inspectdb`, whose file is edited by
  hand, where the explicit string keeps the logical name — and everything derived from it, such as
  `ManyToManyField` join columns — from following a renamed binding.

# Returns
- `String`: The string representation of the model object. A field whose rendering fails is
  omitted from the constructor call and surfaced instead as a `# PormG: field '<name>' … could
  not be rendered …` comment line prepended above the model definition (#70), plus a structured
  `@warn` — never dropped silently. If *every* field fails to render (so the constructor call
  would be fieldless), the whole model definition is emitted **commented out** with a
  `# PormG: model '<name>' had no renderable fields …` marker instead of a throwing
  `Models.Model("<name>")` call, so the generated file still `include`s cleanly (#134).

# Examples
```julia
Driver::Models.ModelType = Models.Model("driver",
  driverid = Models.IDField(),
  forename = Models.CharField(),
  surname = Models.CharField())
```
"""
function Model_to_str(model::Union{ModelType, PormGModel}; contants_julia::Vector{String}=reserved_words, name_is_physical_table::Bool=false, taken_bindings::Set{String}=Set{String}(), taken_names::Set{String}=Set{String}(), binding::Union{String, Nothing}=nothing, omit_derived_name::Bool=false)::String
  fields::String = ""
  render_failures::Vector{String} = String[]
  # Iterate fields by name for deterministic output. Use `sort(collect(...))` rather than
  # `sort(::Dict)` (via `pairs(...) |> sort`), which is deprecated and emits a Warn-level
  # depwarn — that surfaces under CI's depwarn-enabled `Pkg.test` run and trips the #70
  # render-failure test's "healthy model → no warn" assertion.
  # Captured BEFORE the loop: a sanitized identifier must not steal a column that appears LATER in
  # the sorted iteration (`_id` -> `id` on a model that also has a real `id`). `taken` accumulates
  # what has already been emitted.
  raw_keys::Set{String} = Set(String(k) for k in keys(model.fields))
  taken::Set{String} = Set{String}()
  # column -> emitted identifier, for every field this loop RENAMES. `UniqueConstraint(fields = …)`
  # below names fields by their key, so it has to be translated through this or the generated file
  # declares a constraint over a field it no longer contains.
  renamed::Dict{String, String} = Dict{String, String}()
  # Columns that actually REACHED the output. A field can be dropped two ways — the #70 render-failure
  # `catch` below, and the ManyToManyField `continue` — and a constraint naming a dropped field is the
  # same unloadable-file failure as a constraint naming a renamed one.
  rendered::Set{String} = Set{String}()
  for (field_name, field) in sort(collect(model.fields); by = first)
    db_field_name::String = field_name  # real column name, before sanitizing — diagnostics must show this one
    struct_name::Symbol = nameof(typeof(field)) |> string |> x -> x[2:end] |> Symbol
    sets::Vector{String} = []
    # Pick a legal Julia identity for the field and pin the real column with `db_column` (#317).
    # This replaces the old `field_name = "_$field_name"` reserved-word prefix — the leading-underscore
    # hatch that `Model(...)` no longer accepts, so re-adding it here generated files that would not
    # reload — and the outright `throw` on a `__`/`@`/`^_` key, which aborted the ENTIRE import on one
    # such column instead of rendering it.
    field_name = _julia_field_identifier(db_field_name, contants_julia, taken, raw_keys)
    push!(taken, field_name)
    if field_name != db_field_name
      renamed[db_field_name] = field_name
      if struct_name == :ManyToManyField
        # `sManyToManyField` carries no `db_column`, AND its field name feeds the derived join-table
        # name (`_many_to_many_table_name`), so a rename here is lossy and unrecorded. Route it
        # through the #70 render-failure path instead of silently renaming a relation. Practically
        # unreachable: an M2M field only exists on a code-declared model, where the declaration guard
        # already rejects an illegal key.
        @warn "Model_to_str: ManyToManyField name is not a legal Julia identifier — emitting marker comment" model=model.name field=db_field_name
        push!(render_failures, "# PormG: field '$(db_field_name)' (ManyToManyField) could not be rendered: a ManyToManyField has no db_column, so its name cannot be remapped to a legal Julia identifier — rename the relation by hand. — field omitted.")
        continue
      elseif field_db_column(field, db_field_name) == db_field_name
        # Anti-clobber: only when the KEY is what states the column. A field that already carries an
        # explicit `db_column` has it emitted from the struct diff by `_model_to_str_general` below,
        # and this rename must touch the Julia-side identity only.
        push!(sets, "db_column=$(format_string(db_field_name))")
      end
    end
    try
      fields = if struct_name in [:ForeignKey, :OneToOneField]
        _model_to_str_foreign_key(field_name, field, struct_name, sets, fields)
      elseif struct_name == :ManyToManyField
        _model_to_str_many_to_many(field_name, field, sets, fields)
      elseif struct_name == :ArrayField
        _model_to_str_array(field_name, field, sets, fields)
      else
        _model_to_str_general(field_name, field, struct_name, sets, fields)
      end
      push!(rendered, db_field_name)
    catch e
      # Never drop a field silently (#70). Program-state errors surface loudly (#69 guard);
      # anything else logs and emits a visible marker comment in the generated output —
      # the inspectdb/schema-dump convention: the artifact itself shows the gap.
      (e isa InterruptException || e isa StackOverflowError) && rethrow()
      @warn "Model_to_str: field render failed — emitting marker comment" model=model.name field=db_field_name field_type=struct_name exception=e
      push!(render_failures, "# PormG: field '$(db_field_name)' ($(struct_name)) could not be rendered: $(replace(sprint(showerror, e), "\n" => " ")) — field omitted.")
    end
  end
  # Composite uniqueness (#19): emit model-level UniqueConstraints so inspectdb/import output
  # round-trips through the `constraints=` kwarg on Model(...). Only when ≥1 field rendered —
  # an all-failed model (fields == "") stays commented-out below, constraints included.
  #
  # #742: CheckConstraints go in the SAME list — a second `constraints =` keyword would not parse — and
  # a model declaring only checks still gets one. A check's condition is SQL over physical columns, so
  # the field-rename map below does not apply to it: it is emitted verbatim.
  if fields != "" && (!isempty(model.cache.unique_constraints) || !isempty(model.cache.check_constraints))
    ucs = _declared_unique_constraints(model)
    ccs = declared_check_constraints(model)
    if !isempty(ucs) || !isempty(ccs)
      rendered_constraints = String[]
      for c in ucs
        cfields = String[String(f) for f in c.fields]
        # A constraint over a field that never reached the output cannot be declared: on reload
        # `_apply_unique_constraints!` raises "UniqueConstraint references unknown field 'boom'" and
        # the whole generated file fails. Drop it with a visible marker rather than emit a file that
        # does not load — the #70 convention, applied one level up (#317).
        missing_fields = filter(f -> !(f in rendered), cfields)
        if !isempty(missing_fields)
          @warn "Model_to_str: UniqueConstraint references a field that did not render — emitting marker comment" model=model.name fields=cfields missing=missing_fields
          push!(render_failures, "# PormG: UniqueConstraint over ($(join(cfields, ", "))) could not be rendered: field(s) $(join(missing_fields, ", ")) did not render — constraint omitted.")
          continue
        end
        # A constraint names its fields by KEY, and the loop above may have renamed some of those
        # keys to legal Julia identifiers (#317). Translate through `renamed` — a constraint over the
        # old key would be rejected the same way. Identity fallback for anything not renamed, which
        # is the common case.
        cols = join((format_string(get(renamed, f, f)) for f in cfields), ", ")
        namepart = c.name === nothing ? "" : ", name = $(format_string(String(c.name)))"
        # #934: a functional one names no field — its members are SQL over physical columns, emitted
        # verbatim as an `Index`'s are; a partial one adds its condition. A plain one renders as before.
        memberpart = isempty(c.expressions) ? "fields = ($(cols),)" :
          "expressions = ($(join((format_string(e) for e in c.expressions), ", ")),)"
        condpart = c.condition === nothing ? "" : ", condition = $(format_string(c.condition))"
        # Trailing comma keeps a single-field tuple valid Julia: ("a",)
        push!(rendered_constraints, "Models.UniqueConstraint($(memberpart)$(namepart)$(condpart))")
      end
      for c in ccs
        push!(rendered_constraints,
              "Models.CheckConstraint(condition = $(format_string(c.condition)), name = $(format_string(c.name)))")
      end
      isempty(rendered_constraints) ||
        (fields *= ",\n  constraints = [$(join(rendered_constraints, ", "))]")
    end
  end
  # Composite indexes (#347): the exact sibling of the block above, for the `indexes=` kwarg. Emitted
  # AFTER `constraints` so the generated kwarg order is deterministic, and gated the same way — an
  # all-failed model stays commented-out below, indexes included. Reuses `rendered` (a field that
  # never reached the output) and `renamed` (a field the loop above re-spelled to a legal Julia
  # identifier) for the same two reasons the constraints block does: either one would otherwise emit
  # a declaration `_apply_indexes!` rejects on reload, so the generated file would not load.
  if fields != "" && !isempty(model.cache.composite_indexes)
    ixs = model.cache.composite_indexes
    if !isempty(ixs)
      rendered_indexes = String[]
      for ix in ixs
        # #934: the `include` payload names fields too, and must render like the key fields.
        ifields = String[String(f) for f in Iterators.flatten((ix.fields, ix.include))]
        missing_fields = filter(f -> !(f in rendered), ifields)
        if !isempty(missing_fields)
          @warn "Model_to_str: Index references a field that did not render — emitting marker comment" model=model.name fields=ifields missing=missing_fields
          push!(render_failures, "# PormG: Index over ($(join(ifields, ", "))) could not be rendered: field(s) $(join(missing_fields, ", ")) did not render — index omitted.")
          continue
        end
        # #29: a descending member keeps Django's `-` in front of its (possibly re-spelled) name.
        # An expression index names no field: its members are SQL over physical columns, which the
        # field-rename map does not apply to — emitted verbatim, as a CheckConstraint's condition is.
        memberpart = if isempty(ix.expressions)
          "fields = ($(join((format_string((d ? "-" : "") * get(renamed, f, f))
                             for (f, d) in zip(ix.fields, ix.descending)), ", ")),)"
        else
          "expressions = ($(join((format_string(e) for e in ix.expressions), ", ")),)"
        end
        namepart = ix.name === nothing ? "" : ", name = $(format_string(String(ix.name)))"
        # Only what differs from the default is written, so a plain index renders exactly as before.
        methodpart = ix.method == "btree" ? "" : ", method = $(format_string(ix.method))"
        opcpart = all(isnothing, ix.opclasses) ? "" :
          ", opclasses = ($(join((o === nothing ? "nothing" : format_string(o) for o in ix.opclasses), ", ")),)"
        condpart = ix.condition === nothing ? "" : ", condition = $(format_string(ix.condition))"
        includepart = isempty(ix.include) ? "" :
          ", include = ($(join((format_string(get(renamed, f, f)) for f in ix.include), ", ")),)"
        # Trailing comma keeps a single-member tuple valid Julia: ("a",)
        push!(rendered_indexes, "Models.Index($(memberpart)$(namepart)$(methodpart)$(opcpart)$(condpart)$(includepart))")
      end
      isempty(rendered_indexes) ||
        (fields *= ",\n  indexes = [$(join(rendered_indexes, ", "))]")
    end
  end
  # #360: a caller that had to know this binding BEFORE rendering (the inspectdb importers, which
  # rewrite every FK `.to` to its target's final binding in a pass 1) passes the string it already
  # computed rather than letting this function re-derive it. ONE derivation, not two — the drift
  # `_model_binding_name`'s docstring warns about would here mean an FK silently addressing a
  # different model, which is the whole point of the issue.
  model_var_name = binding === nothing ? _model_binding_name(String(model.name), contants_julia) : binding
  # #338: two tables can independently arrive at the same binding above — via either branch of
  # `_model_binding_name`, since its fast path deliberately bypasses the sanitizer's own dedup.
  # Applied uniformly, AFTER either path, against the caller's shared `taken_bindings`: the second
  # model in a batch gets a digit suffix instead of silently overwriting the first model's Julia
  # global when the generated file is `include`d.
  _pre_dedupe_binding = model_var_name
  model_var_name = _dedupe_taken(model_var_name, taken_bindings)
  push!(taken_bindings, model_var_name)
  # A caller-supplied binding was already deduped against the same seed in the same order, so this
  # is unreachable by construction — but if it ever fires, the `.to` strings that pass 1 wrote are
  # now stale and point at the wrong model. Warn rather than throw: the file is still loadable, and
  # a throw here would abort an entire import over a defect in PormG, not in the user's schema.
  binding === nothing || model_var_name == _pre_dedupe_binding ||
    @warn "Model_to_str: caller-supplied binding collided and was renamed; foreign keys aimed at this model may now resolve elsewhere" model=model.name wanted=_pre_dedupe_binding renamed_to=model_var_name
  # Round-trip the physical table name as `db_table=` (#59). Two sources, one kwarg:
  #
  #  1. An explicit `db_table` on the model — emitted verbatim so a reload reproduces it. This is
  #     also how a **Django app label** reaches the output (#345/#346): the importer resolves
  #     `Meta.db_table` or `<app label>_<lowercased class>` and calls `_apply_db_table!` before
  #     rendering. It used to be derived HERE from `settings.django_prefix`, which could not survive
  #     multi-app import — one `Settings` field cannot hold `core`, `access` and `imports` at once —
  #     and meanwhile the importer had to mirror this function's precedence to pin M2M join tables.
  #     One derivation, in the only place that knows the label per model.
  #  2. An INTROSPECTED name (`name_is_physical_table`) that the positional slot would not reproduce:
  #     not already lowercase, or leading-underscore. On that path `model.name` IS the live table
  #     name, so before `db_table` existed `inspectdb` on `Driver_Profile` generated
  #     `Model("driver_profile", …)` — a declaration pointing at a *different* table (the #300 split,
  #     arrived at from the other end), and on `_order` it generated a file that would not even load
  #     (the #306 guard). Pinning the original spelling fixes both.
  #
  # The caller must SAY which it has: the Django importer's `model.name` is a Python CLASS name, not
  # a table name — its physical table genuinely IS the lowercased form — so inferring "not lowercase
  # ⇒ physical" from the string would make it pin a table that does not exist.
  #
  # `model_has_db_table`/`model_table_name` rather than `model.db_table`: the signature accepts any
  # `PormGModel`, and only `ModelType` is guaranteed to carry the field.
  pin_introspected = name_is_physical_table &&
                     (model.name != lowercase(model.name) || startswith(model.name, "_"))
  # An explicit `db_table` is ABSOLUTE, exactly as in Django, so it stays first.
  db_table_abs = if model_has_db_table(model)
    model_table_name(model)
  elseif pin_introspected
    String(model.name)
  else
    nothing
  end
  db_table_part = db_table_abs === nothing ? "" : ", db_table = $(format_string(db_table_abs))"
  # The positional slot drops leading underscores ONLY when the real table is being pinned as
  # `db_table` above — the two are one decision, not two. Stripping without pinning is precisely the
  # "generated declaration silently addresses a different table" defect the `name_is_physical_table`
  # gate exists to prevent: an unprefixed Django import of `_InternalThing` maps to table
  # `_internalthing`, so emitting `internalthing` there would be wrong.
  #
  # The condition is `db_table_abs !== nothing` rather than `pin_introspected` (#345). Those agreed
  # while the introspection pin was the only pin; they no longer do, and the difference is a file
  # that does not load. `_validate_positional_model_name` rejects a leading underscore REGARDLESS of
  # `db_table`, so with the app prefix now living in `db_table`, `class _Internal` under prefix
  # `myapp` would emit `Model("_internal", db_table = "myapp__internal")` and throw at include time —
  # where before #345 it emitted the (loadable) `Model("myapp__internal")`. Keying on the pin instead
  # restores that, and closes the same hole for an explicit `Meta.db_table`, which had it all along.
  #
  # An ALL-underscore table (`_`, `___`) strips to the empty string, which as a positional name
  # silently means "derive from the binding". Emitting the unstripped `_` instead is no better — the
  # #306 guard rejects it, so the generated file did not load. Since this branch is only reached when
  # `db_table` is pinning the real name anyway, the positional slot is free to take a placeholder that
  # the guard accepts (#317).
  #
  # The positional slot is the LOGICAL handle and nothing else (#345). It is `lowercase(model.name)`,
  # which for the Django importer is `lowercase(<class name>)` — Django's own derivation
  # (`model.__name__.lower()`), so `Pit_lane` -> "pit_lane" and `ImportBatch` -> "importbatch" both agree
  # with the app's real table minus its prefix. The prefix itself is pinned as `db_table` above.
  _pins_table = db_table_abs !== nothing
  _lowered = model.name |> lowercase
  _stripped_name = _pins_table ? lstrip(_lowered, '_') : _lowered
  model_name_abs = if !isempty(_stripped_name)
    String(_stripped_name)
  elseif _pins_table
    # `db_table` carries the truth; this is only the logical handle, so any name the guard accepts
    # will do. The sanitizer yields `col` for an all-underscore name.
    lowercase(_julia_field_identifier(_lowered, contants_julia, Set{String}(), Set{String}()))
  else
    _lowered
  end
  # #338: two tables can independently arrive at the same POSITIONAL name too — not just the
  # all-underscore case above, but also e.g. `Driver` (pin_introspected, db_table already pinned)
  # and `driver` (not pin_introspected, db_table_abs still `nothing` above) both lowering to
  # "driver". Dedup against the caller's shared `taken_names` same as the binding above — but unlike
  # the binding, this string can BE the physical table (`model_table_name` falls back to it whenever
  # `db_table` is unset), so a dedup that invents "driver2" with nothing pinning "driver" would leave
  # the model loading cleanly while querying a table that does not exist — worse than the shadowing
  # bug this issue is about. So: when dedup actually changes the string AND nothing already pinned
  # the table (`db_table_abs === nothing`), pin the PRE-dedup name explicitly, the same way
  # `pin_introspected` already pins one for a leading-underscore/mixed-case name above.
  #
  # #345 adds a third way `db_table_abs` is already non-`nothing` here, and the guard handles it
  # unchanged: under a Django app prefix the physical table is pinned for every model, so a dedup
  # renames only the handle. Two classes that collide on `lowercase(name)` then both point at the one
  # table the prefix derives — which is correct, and is a project Django itself rejects
  # ("Conflicting 'x' models in application"), so there is nothing to disambiguate toward.
  _pre_dedupe_name_abs = model_name_abs
  model_name_abs = _dedupe_taken(model_name_abs, taken_names)
  push!(taken_names, model_name_abs)
  if model_name_abs != _pre_dedupe_name_abs && db_table_abs === nothing
    db_table_abs = _pre_dedupe_name_abs
    db_table_part = ", db_table = $(format_string(db_table_abs))"
  end
  # #741: emitted only when false, beside `db_table` — the other table-level option that changes what
  # the migration planner does with the model. A managed model's line is byte-identical to before.
  managed_part = model_is_managed(model) ? "" : ", managed = false"
  # Marker comments sit directly above the model definition in the generated file (#70).
  marker = isempty(render_failures) ? "" : join(render_failures, "\n") * "\n"
  # #1043: the no-name `Model(; …)` form is exactly as good as the positional one when registration
  # would derive the same string from the binding (`format_model_name`, at `set_models` time) — and
  # only then. Compared AFTER both dedups, so a renamed name or binding keeps the name explicit
  # without a special case for either. Never for a leading underscore: a PormG model name never
  # carries one (#306), and the no-name form would load what that positional gate refuses — so an
  # unpinned `_Internal` keeps the spelling it had, rather than changing what the file loads.
  # The binding is a typed global, `Race::Models.ModelType = …` (#1650, #1663): a plain global has no
  # type the compiler can rely on, so every `M.<Model>` an application writes would start with an
  # untyped read (a dynamic call under the JIT, a verifier row under `juliac --trim`). The typed global
  # reads like a `const` and reloads as an ordinary assignment, which reaches a running task too. A
  # plain or `const` file still loads; this is what PormG writes.
  omit_name = omit_derived_name && !startswith(model_name_abs, "_") &&
              model_name_abs == format_model_name(model_var_name)
  if fields == ""
    # Every field failed to render (or the model has none): a `Models.Model("name")` call with no
    # field keywords throws `ModelDefinitionError` at include time, which would abort loading the
    # ENTIRE generated module (#134). Comment the definition out — with an explanatory
    # marker — so the file still loads and the user sees exactly which model to fix by hand. Mirrors
    # Rails' SchemaDumper, which comments out a table it can't dump so schema.rb stays loadable.
    #
    # #612 widened that guard to the `db_table =` arity as well, so the commented-out line below
    # would throw for the same reason if it were ever uncommented as-is. That is the intended
    # reading: it is a stub to fix by hand, not a definition to restore. It keeps the explicit name
    # even under `omit_derived_name` (#1043): hand-edited is the case that option leaves explicit.
    note = "# PormG: model '$(model_name_abs)' had no renderable fields — definition commented out."
    result = """$(marker)$(note)\n# $(model_var_name)::Models.ModelType = Models.Model($(format_string(model_name_abs))$db_table_part$managed_part)"""
  elseif omit_name
    # Every part after the name opens with its own separator (`", db_table = …"`, `",\n  id = …"`);
    # with no name before it, the first one has nothing to separate.
    args = chopprefix(chopprefix("$db_table_part$managed_part$fields", ","), " ")
    result = """$(marker)$(model_var_name)::Models.ModelType = Models.Model($(args))"""
  else
    result = """$(marker)$(model_var_name)::Models.ModelType = Models.Model($(format_string(model_name_abs))$db_table_part$managed_part$fields)"""
  end
  @info(result)

  return result
end
# True when `Model_to_str` already pinned `db_column` for this field because it had to rename the
# field's Julia identity (#317). The struct diff below must then NOT emit its own — Julia rejects a
# repeated keyword argument at PARSE time, so a duplicate produces a file that will not even load.
# Only reachable for a field carrying `db_column = ""` (empty is "unset" to `field_db_column`, but
# differs from the `nothing` default the diff compares against), and the pinned value is the truthful
# one in that case.
_db_column_already_pinned(sets)::Bool = any(s -> startswith(s, "db_column="), sets)

# The keyword arguments that rebuild `field`: every slot that differs from `baseline`, the instance
# the same constructor builds with no keywords. `skip` names slots no constructor takes as a keyword.
function _field_kwarg_sets!(sets, field, baseline; skip = (), pinned::Bool = false)
  for sfield in fieldnames(typeof(field))
    pinned && sfield === :db_column && continue
    # No constructor takes a `formatter` keyword — the struct derives it from the others. It can
    # differ from the zero-argument instance's (#28: `unpack_ipv4 = true` picks
    # `format_inet_unpacked_sql`), and emitting it would write a keyword the reload only warns about.
    # `display.jl` skips it for the same reason.
    sfield === :formatter && continue
    sfield in skip && continue
    if _slot_in_call(field, baseline, sfield)
      push!(sets, """$sfield=$(getfield(field, sfield) |> _source_literal)""")
    end
  end
  return sets
end

# A slot's value as source text. A `Decimal` (`DecimalField`'s default, #1955) is written as its digits in a
# string, which the constructor reads back exactly: as a bare literal it would load as a `Float64`.
_source_literal(v) = format_string(v)
_source_literal(v::Decimals.Decimal) = format_string(_pg_decimal_text(v))
# A `Date`/`Time` default (#1954: a microsecond time default now reads back from the catalog) as its text, which the
# constructor reads back: bare, `default=2024-01-05` is a subtraction and `default=09:30:00.123456` a range.
_source_literal(v::Union{Dates.Date, Dates.Time}) = format_string(string(v))

function _model_to_str_general(field_name, field, struct_name, sets, fields)
  stadard_field = getfield(@__MODULE__, struct_name)()
  _field_kwarg_sets!(sets, field, stadard_field; pinned = _db_column_already_pinned(sets))
  if struct_name == :IDField
    fields = ",\n  $field_name = Models.$struct_name($(join(sets, ", ")))" * fields
  else 
    fields *= ",\n  $field_name = Models.$struct_name($(join(sets, ", ")))"
  end
  return fields
end
function _model_to_str_foreign_key(field_name, field, struct_name, sets, fields)
  to::String = ""
  pinned = _db_column_already_pinned(sets)
  for sfield in fieldnames(typeof(field))
    pinned && sfield === :db_column && continue
    # #360: `to_table` is an introspection-only breadcrumb — the physical parent table, recorded so
    # the importers can rewrite `.to` to the target's final binding in a pass 1 BEFORE rendering. By
    # the time we get here that rewrite has happened and `to` below is already correct, so the slot
    # has nothing left to say. It is skipped rather than emitted because `ForeignKey`/`OneToOneField`
    # accept no such kwarg — `_common_kwargs` refuses it (#1333; it used to warn and drop it), so
    # emitting it would make the generated file fail to load. The skip is load-bearing.
    sfield === :to_table && continue
    # #62: `.to` may now be a resolved PormGModel (set_models / migration prelude write
    # back the model). Emit its generated variable name via `_model_binding_name` — the SAME
    # expression `Model_to_str` uses for the binding itself, and the two MUST agree because
    # `_resolve_target_model` resolves a String `.to` by binding lookup alone. So a model-`.to`
    # serializes identically to the string a user would have declared. (The only live caller, the
    # import flow, always has a string `.to`; this branch is defensive, locked by a round-trip test.)
    # It was bare `uppercasefirst` until #360 — which agrees for a name that is already a legal
    # identifier, but emits an unresolvable `.to` for one that is not: a model named `driver profile`
    # binds as `Driver_profile` and serialized as `"Driver profile"`.
    sfield == :to && (v = getfield(field, sfield); to = v isa PormGModel ? _model_binding_name(v.name) : v; continue)
    if getfield(field, sfield) != getfield(ForeignKey(""), sfield)
      push!(sets, """$sfield=$(getfield(field, sfield) |> format_string)""")
    end
  end
  # `format_string`, not raw interpolation: `to` is a live parent TABLE name on the inspectdb path,
  # so a `"` or `$` in it would emit source that does not parse (#317).
  fields *= ",\n  $field_name = Models.$struct_name($(format_string(String(to))), $(join(sets, ", ")))"
  return fields
  
end

# #28: an `ArrayField` is the one field whose constructor takes a positional FIELD, so it cannot be
# diffed against a zero-argument instance. The base field renders as its own constructor call, and
# the array's keywords are diffed against `ArrayField(base)` — the instance the same base builds with
# no keywords — so only what the declaration actually said is emitted.
function _model_to_str_array(field_name, field, sets, fields)
  base = field.base_field
  base_name = Symbol(chopprefix(String(nameof(typeof(base))), "s"))
  base_sets = _field_kwarg_sets!(String[], base, getfield(@__MODULE__, base_name)())
  base_call = "Models.$base_name($(join(base_sets, ", ")))"
  _field_kwarg_sets!(sets, field, ArrayField(base); skip = (:base_field,),
                     pinned = _db_column_already_pinned(sets))
  fields *= ",\n  $field_name = Models.ArrayField($base_call$(isempty(sets) ? "" : ", " * join(sets, ", ")))"
  return fields
end

function _model_to_str_many_to_many(field_name, field, sets, fields)
  to = field.to isa PormGModel ? field.to.name : field.to
  field.through !== nothing && push!(sets, "through=$(format_string(field.through isa PormGModel ? field.through.name : field.through))")
  field.related_name !== nothing && push!(sets, "related_name=$(format_string(field.related_name))")
  field.db_table !== nothing && push!(sets, "db_table=$(format_string(field.db_table))")
  field.source_field !== nothing && push!(sets, "source_field=$(format_string(field.source_field))")
  field.target_field !== nothing && push!(sets, "target_field=$(format_string(field.target_field))")
  field.verbose_name !== nothing && push!(sets, "verbose_name=$(format_string(field.verbose_name))")
  # `format_string` for the same reason as the ForeignKey site above (#317).
  fields *= ",\n  $field_name = Models.ManyToManyField($(format_string(String(to)))$(isempty(sets) ? "" : ", " * join(sets, ", ")))"
  return fields
end

# ---
# Tools to manage models
#

function foreign_keys_in_model(model::PormGModel)
  fks = Dict{String, Any}()
  for (fname, field) in model.fields
    if hasfield(typeof(field), :to) && !is_many_to_many_field(field)   # detects ForeignKey / OneToOneField
      fks[fname] = field
    end
  end
  return fks
end


#═══════════════════════════════════════════════════════════════════════════════
# SECTION: SQL Formatters
#═══════════════════════════════════════════════════════════════════════════════


# `Integer`, not `Int` (#860): an `Int32` or a `UInt8` has the same one base-10 text as the `Int64`
# it would widen to, and `Int` alone sent both to a raw `MethodError`. `Bool` is an `Integer` too,
# but its own method below is the more specific one, and it refuses (#876).
function format_text_sql(value::Union{Integer, Date, DateTime, ZonedDateTime})
    return string(value)
end
function format_text_sql(value::Union{Missing, Nothing})
    return missing
end
# #876: a `Bool` is refused, typed, for #860's reason — it has no single text. Passed through, each
# driver picked one: LibPQ binds `"true"`, SQLite stores `1` as `"1"`, so the same write stored
# different text per engine and `filter("code" => true)` matched on one of them. A text field's
# `default = true` is already a `FieldValidationError`, for the same reason. Its own method, because
# `Bool <: Integer` would otherwise reach the base-10 method above and be written as `"true"`.
function format_text_sql(value::Bool)
  throw(InvalidValueError("A text value must be a String, an integer, a date, or a time. Got a Bool, which has no single text (\"true\", \"1\", \"t\"): pass the text the column holds explicitly, e.g. `string(x)`.", :type))
end
function format_text_sql(value::AbstractString)
  return value
    # return string("'", replace(value, "'" => "`"), "'")    
end
function format_text_sql(value::AbstractArray)
  arrayref::Vector{String} = []
  for v in value
    push!(arrayref, v |> format_text_sql)
  end
  @pormg_debug false
  # return string("(", join(arrayref, ","), ")")
  return arrayref
end
function format_text_sql(value::Time)
  return string(value)
end
# #860: every other type is refused, typed, like the sibling formatters' fallbacks. A float or a
# `Decimal` has no one text to compare a column against — `1.5` and `1.50` are the same number, and
# `string(1e10)` is `"1.0e10"` — so guessing one would match nothing, silently. Without this method the
# value escaped `_guarded_format` as a raw `MethodError`; an `InvalidValueError` is what that guard
# reports as a `FilterError` naming the field, and what the write path raises as is.
function format_text_sql(value)
  throw(InvalidValueError("A text value must be a String, an integer, a date, or a time. Got a $(typeof(value)): pass its text explicitly, e.g. `string(x)`.", :type))
end

"""
    format_binary_sql(value) -> PormGBytes

Coerce a `BinaryField` value into the [`PormGBytes`](@ref) wrapper the parameter collectors bind
as a single blob (#296).

Accepts raw bytes (`Vector{UInt8}`, and any other `AbstractVector{UInt8}` such as the
`Base.CodeUnits` returned by `codeunits`) and an `AbstractString`, which is stored as its
**UTF-8 code units**. The string form is what keeps a column that used to be `TEXT` writable
without an app edit, and it matches the `convert_to(col, 'UTF8')` cast the PostgreSQL migration
uses — so text written before and after the migration lands as the same bytes.

Deliberately *not* routed through `format_text_sql`: its `AbstractArray` method maps itself over
the elements, which throws on `UInt8`, and `ImageField`/`FileField` share `BinaryField`'s `"BLOB"`
type string while storing paths as text.

Raises `InvalidValueError` for anything else — this is the insert/update path, so a bad *value*
is the caller's mistake. Contrast the `BinaryField(default = …)` constructor, which raises
`FieldValidationError` because there the mistake is in the model *definition*.
"""
function format_binary_sql(value::AbstractVector{UInt8})
  return PormGBytes(collect(UInt8, value))
end
function format_binary_sql(value::PormGBytes)
  return value
end
function format_binary_sql(value::AbstractString)
  return PormGBytes(collect(UInt8, codeunits(value)))
end
function format_binary_sql(value::Union{Missing, Nothing})
  return missing
end
function format_binary_sql(value)
  throw(InvalidValueError("A BinaryField value must be raw bytes (`Vector{UInt8}`) or a String, which is stored as its UTF-8 code units. Got: $(typeof(value)). For a hex or Base64 string, decode it first — e.g. `hex2bytes(s)` or `base64decode(s)`.", :type))
end

function _duration_to_nanoseconds(value::Period)::Int64
  if value isa Week
    return Int64(Dates.value(value)) * 7 * 24 * 60 * 60 * 1_000_000_000
  elseif value isa Day
    return Int64(Dates.value(value)) * 24 * 60 * 60 * 1_000_000_000
  elseif value isa Hour
    return Int64(Dates.value(value)) * 60 * 60 * 1_000_000_000
  elseif value isa Minute
    return Int64(Dates.value(value)) * 60 * 1_000_000_000
  elseif value isa Second
    return Int64(Dates.value(value)) * 1_000_000_000
  elseif value isa Millisecond
    return Int64(Dates.value(value)) * 1_000_000
  elseif value isa Microsecond
    return Int64(Dates.value(value)) * 1_000
  elseif value isa Nanosecond
    return Int64(Dates.value(value))
  end

  throw(InvalidValueError("DurationField only supports week/day/time-based periods. Months and years are ambiguous for SQL intervals.", :type))
end

function _duration_to_nanoseconds(value::Dates.CompoundPeriod)::Int64
  total = Int64(0)
  for period in Dates.periods(value)
    total += _duration_to_nanoseconds(period)
  end
  return total
end

const _DURATION_FORMATS_MSG = "Accepted formats: HH:MM:SS(.sss), M:SS(.sss), or SS(.sss)."

# The signed nanoseconds a duration string spells — one parser for the three accepted forms,
# `H:MM:SS(.f)`, `M:SS(.f)` and bare `SS(.f)`, so a string reaches the writer the way a `Period`
# does: as one count, rendered by `_duration_nanoseconds_to_string`. Before #891 each form rebuilt
# the text from its own captures and nothing folded a field past its range: `"125:30"` was written
# `"00:125:30"`, `"120"` was `"00:00:120"` and `"01:75:00"` passed through unchanged — none of them
# the shape `Dialect._parse_sqlite_interval` reads back, and `Dialect._sqlite_interval_ms` (two
# minute digits) parsed `"00:125:30"` as 12:05, silently.
#
# The leading field is unbounded on input, which is what makes `"125:30"` read as minutes; the
# fields after it keep their two digits, as before. A fraction is truncated to the nanosecond, the
# precision the writer and both readers carry, and a count past `Int64` is as invalid as any other
# unreadable duration.
#
# `String(value)`, NOT `string(value)`, and before `strip` (#598). Base defines `match` only for
# `String`, `SubString{String}` and `AnnotatedString`; every other `AbstractString` raises
# `ArgumentError: regex matching is only available for the String and AnnotatedString types` —
# neither a `PormGError` nor anything the caller can act on. `strip` PRESERVES the input's string
# type, and `string` is identity for some `AbstractString`s — `string(::LazyString)` returns the
# `LazyString` — so neither makes the match safe. Measured, not assumed; #598's own write-up
# recommends the `string` spelling, and it does not hold.
function _duration_string_nanoseconds(value::AbstractString)::Int64
  stripped = strip(String(value))
  isempty(stripped) && throw(InvalidValueError("The duration cannot be empty", :format))
  # `[0-9]`, not `\d` (#1898): PCRE matches every Unicode digit with `\d`, so `"٠٠:٠٠:٠١.٥"` passed the match and
  # `parse(Int64, …)` below raised a bare `ArgumentError` instead of the `InvalidValueError` this function means.
  # Every regex that parses a caller's value spells digits this way; test_ascii_digit_regexes_1898.jl holds the list.
  m = match(r"^([+-]?)(?:(?:([0-9]+):)?([0-9]+):)?([0-9]+)(?:\.([0-9]+))?$", stripped)
  invalid() = InvalidValueError("The duration is invalid. $(_DURATION_FORMATS_MSG)", :format)
  m === nothing && throw(invalid())
  sign, hours, minutes, seconds, fraction = m.captures
  # The two-digit rule for every field after the leading one.
  minutes !== nothing && length(seconds) != 2 && throw(invalid())
  hours !== nothing && length(minutes) != 2 && throw(invalid())
  nanos = fraction === nothing ? Int64(0) : parse(Int64, rpad(first(fraction, 9), 9, '0'))
  total = try
    whole = Int64(0)
    for (field, unit) in ((hours, 3600), (minutes, 60), (seconds, 1))
      field === nothing && continue
      whole = Base.Checked.checked_add(whole, Base.Checked.checked_mul(parse(Int64, field), Int64(unit)))
    end
    Base.Checked.checked_add(Base.Checked.checked_mul(whole, Int64(1_000_000_000)), nanos)
  catch e
    e isa OverflowError || rethrow()
    throw(InvalidValueError("The duration is out of range. $(_DURATION_FORMATS_MSG)", :range))
  end
  return sign == "-" ? -total : total
end

_normalize_duration_string(value::AbstractString)::String =
  _duration_nanoseconds_to_string(_duration_string_nanoseconds(value))

function _duration_nanoseconds_to_string(total_nanoseconds::Int64)::String
  sign = total_nanoseconds < 0 ? "-" : ""
  remaining = abs(total_nanoseconds)

  hours, remaining = divrem(remaining, 3_600_000_000_000)
  minutes, remaining = divrem(remaining, 60_000_000_000)
  seconds, nanoseconds = divrem(remaining, 1_000_000_000)

  fraction = ""
  if nanoseconds != 0
    fraction = "." * rstrip(_zero_pad(string(nanoseconds), 9), '0')
  end

  return "$(sign)$(_zero_pad(string(hours), 2)):$(_zero_pad(string(minutes), 2)):$(_zero_pad(string(seconds), 2))$(fraction)"
end

# `lpad(s, n, '0')` for the ASCII text above (digits, and a `-` only for `typemin(Int64)`), `n <= 9`.
# Base's `lpad` with a `Char` pad reaches `repeat(::Char, ::Integer)` through an `@invoke` on the
# abstract `Integer`, a call a `juliac --trim` build cannot compile (#1599, layer 3).
_zero_pad(s::String, n::Int)::String =
  (m = n - ncodeunits(s); m <= 0 ? s : SubString("000000000", 1, m) * s)

function format_duration_sql(value::Union{Missing, Nothing})
  return missing
end

function format_duration_sql(value::AbstractString)
  return _normalize_duration_string(value)
end

function format_duration_sql(value::Period)
  return _duration_nanoseconds_to_string(_duration_to_nanoseconds(value))
end

function format_duration_sql(value::Dates.CompoundPeriod)
  return _duration_nanoseconds_to_string(_duration_to_nanoseconds(value))
end

function format_duration_sql(value)
  throw(InvalidValueError("The duration must be a Period, CompoundPeriod, or a string in HH:MM:SS(.sss), M:SS(.sss), or SS(.sss) format", :type))
end

# ─────────────────────────────────────────────────────────────────────────────
# UUID formatting
# ─────────────────────────────────────────────────────────────────────────────

const _UUID_REGEX = r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"

function format_uuid_sql(value::UUID)
  return string(value)
end

function format_uuid_sql(value::Union{Missing, Nothing})
  return missing
end

function format_uuid_sql(value::AbstractString)
  # `String`, not `string` (#598). This method is not broken either way — `occursin` has a generic
  # `AbstractString` fallback where `match` does not — but it is the shape the other formatters are
  # written against, and `string(::LazyString)` is the identity, so modelling `string` here is how
  # the defect gets copied into the next regex-bearing formatter.
  s = strip(String(value))
  occursin(_UUID_REGEX, s) || throw(InvalidValueError("The value is not a UUID. Expected format: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx", :format))
  return lowercase(s)
end

function format_uuid_sql(value)
  throw(InvalidValueError("The value must be a UUID or a string in the format xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx", :type))
end

# ─────────────────────────────────────────────────────────────────────────────
# JSON formatting
# ─────────────────────────────────────────────────────────────────────────────

function format_json_sql(value::Union{Missing, Nothing})
  return missing
end

# #954 — a NUL in a JSON value is refused on every backend, the way #951 refuses one in text. JSON
# writes it as the escape `\u0000`, so no NUL character is bound and the #951 checks never see it,
# but PostgreSQL `jsonb` cannot store that escape (SQLSTATE 22P05): the statement failed as a
# `StatementError`, while SQLite stored it. Refusing it everywhere keeps the engines aligned.
#
# Checked on the SERIALIZED text — what would actually bind — so a key, a nested value and a struct
# JSON.jl lowers are all covered. The escape counts only when an even number of backslashes precede
# it: `"\\u0000"` is an escaped backslash followed by the text `u0000`, six legitimate characters.
const _JSON_NUL_ESCAPE = r"(?<!\\)(?:\\\\)*\\u0000"
_json_has_nul_escape(s::AbstractString) = occursin("u0000", s) && occursin(_JSON_NUL_ESCAPE, s)

# Never the value itself, as for #951: a JSON document can carry a secret. Raised with kind
# `:json_nul` and no location; the funnel that knows the field and row attaches them (#971).
const JSON_NUL_REASON = "PostgreSQL jsonb cannot store one, so PormG refuses it on every backend, " *
  "before the statement is sent. Remove or replace the NUL."
const JSON_NUL_REFUSAL = "A JSONField value contains a NUL character (\\0, written \\u0000 in JSON). " * JSON_NUL_REASON

function _refuse_json_nul(json::AbstractString)
  _json_has_nul_escape(json) && throw(InvalidValueError(JSON_NUL_REFUSAL, :json_nul))
  return json
end

function format_json_sql(value::AbstractString)
  try
    JSON.parse(value)
  catch e
    # #472: a cancelled import is not invalid JSON. `JSON.parse` over a large value is a wide
    # window, and this converter is handed to `validate_default`, so without the carve-out a Ctrl-C
    # arrived at introspection's warn-and-drop guard disguised as a bad column default.
    (e isa InterruptException || e isa StackOverflowError) && rethrow()
    throw(InvalidValueError("The text is not valid JSON.", :format))
  end
  return _refuse_json_nul(value)
end

function format_json_sql(value::Union{AbstractDict, AbstractVector, NamedTuple})
  io = IOBuffer()
  text = try
    _write_json_value(io, value, Any[]) ? String(take!(io)) : _json_text_other(value)
  catch e
    e isa ArgumentError || rethrow()
    _refuse_no_json_form()
  end
  return _refuse_json_nul(text)
end
# JSON.jl raises an `ArgumentError` for a NaN, an infinity, and an object key it has no text for (`nothing`, an array; a
# number, a tuple or a type has one). `create` and `update` let it out raw: no `PormGError`, and no field named. A type's
# own `StructUtils.lower` can raise one too, so the message gives the usual causes, not the cause.
@noinline _refuse_no_json_form() = throw(InvalidValueError(
  "The value has no JSON form. The usual causes are a NaN or infinite number (store `nothing` for a missing one) and " *
  "an object key with no text form.", :format))

# The JSON text of a container PormG writes (#1737): the same bytes `JSON.json(value)` gives, built without handing
# JSON.jl a value whose type inference cannot name. `JSON.json` over a container of `Any` or of an abstract `Number`
# is compiled with a call to JSON.jl's `tostring(::Number)`; DataDecimalsJSONExt, which loads at run time beside
# MySQL.jl but not while `PormGMySQLExt` precompiles, adds `tostring(::AbstractDecimal)`, and that invalidated every
# compiled caller up to the extension's render chain, so each MySQL first read recompiled it (8.9 s for a typed
# read). Here each scalar is written by `JSON.json` at its concrete type (an integer by `print`, the same digits), and
# the kinds a JSON document holds are walked by `isa`, inferred once at `Any` (`@nospecializeinfer`), so no compiled
# code depends on that method.
#
# The walk takes a document whole or not at all. It returns `false` on any value it does not take (a struct, a
# `NamedTuple`, an `OrderedDict` or `JSON.Object`, a `Symbol`-keyed dict, a typed vector it has no arm for), on a
# container already on its path (a cycle, which JSON.jl writes as `null`), or past `_JSON_WALK_DEPTH`; the caller then
# writes the whole value with `JSON.json` through a run-time call (`_json_text_other`), so the text is JSON.jl's in
# every case. That call has to be a real one: `JSON.json(v)` over `v::Any` is still inferred, at `json(::Any)`
# (JSON.jl's one method), and that compiled body holds the same edge. A trimmed build compiles the walk's arms
# statically; a document the walk gives up on is a run-time call there too, as JSON.jl's own dispatch on it was.
const _JSON_WALK_DEPTH = 64
@noinline Base.@nospecializeinfer function _write_json_value(io::IOBuffer, @nospecialize(v), path::Vector{Any})::Bool
  if v isa String
    write(io, JSON.json(v))
  elseif v isa SubString{String}
    write(io, JSON.json(String(v)))
  elseif v isa Bool
    write(io, v ? "true" : "false")
  elseif v isa Int64
    print(io, v)
  elseif v isa Int32
    print(io, v)
  elseif v isa Float64
    write(io, JSON.json(v))
  elseif v isa Float32
    write(io, JSON.json(v))
  elseif v isa Decimal
    write(io, JSON.json(v))
  elseif v === nothing || v === missing
    write(io, "null")
  elseif length(path) >= _JSON_WALK_DEPTH || any(p -> p === v, path)
    return false
  elseif v isa Dict{String, Any}
    return _write_json_object(io, v, path)
  elseif v isa Dict{String, String}
    return _write_json_object(io, v, path)
  elseif v isa Dict{String, Int64}
    return _write_json_object(io, v, path)
  elseif v isa Dict{String, Bool}
    return _write_json_object(io, v, path)
  elseif v isa Dict{String, Float64}
    return _write_json_object(io, v, path)
  elseif v isa Vector{Any}
    return _write_json_array(io, v, path)
  elseif v isa Vector{String}
    return _write_json_array(io, v, path)
  elseif v isa Vector{Int64}
    return _write_json_array(io, v, path)
  elseif v isa Vector{Float64}
    return _write_json_array(io, v, path)
  else
    return false
  end
  return true
end
# A `Dict`'s keys are written sorted, as JSON.jl writes a plain `Dict` (its `sort_keys = nothing` default), so the text
# is the same for the same contents whatever the hash order: SQLite binds and compares a JSON value as this text.
function _write_json_object(io::IOBuffer, d::Dict{String}, path::Vector{Any})::Bool
  push!(path, d)
  write(io, '{')
  for (i, (k, x)) in enumerate(sort!(collect(d); by = first))
    i == 1 || write(io, ',')
    write(io, JSON.json(k))
    write(io, ':')
    _write_json_value(io, x, path) || return false
  end
  write(io, '}')
  pop!(path)
  return true
end
function _write_json_array(io::IOBuffer, a::Vector, path::Vector{Any})::Bool
  push!(path, a)
  write(io, '[')
  for (i, x) in enumerate(a)
    i == 1 || write(io, ',')
    _write_json_value(io, x, path) || return false
  end
  write(io, ']')
  pop!(path)
  return true
end
# The whole value, written by JSON.jl through a run-time call (`Base.inferencebarrier`), so no compiled body holds its
# methods' edges (see `_write_json_value`).
@noinline Base.@nospecializeinfer _json_text_other(@nospecialize(v))::String = Base.inferencebarrier(JSON.json)(v)::String

function format_json_sql(value::Union{Bool, Integer, AbstractFloat})
  try
    return JSON.json(value)
  catch e
    e isa ArgumentError || rethrow()
    _refuse_no_json_form()
  end
end

# Reached by a `JSONField(default = …)` of another type (a write refuses one first, in `_validate_json_value`) and by a
# filter's JSON document of one (`@jcontains`), so the text names no field: the caller's prefix does, such as
# `validate_default`'s "Invalid default value for JSONField:" (#1968).
function format_json_sql(value)
  throw(InvalidValueError("a JSON value must be a JSON string, a Dict, a Vector, a NamedTuple or a scalar, got $(typeof(value)).", :type))
end

# The spellings a numeric String may take (#773): an optional sign, base-10 digits with at most one
# point, an optional exponent. `[0-9]`, not `\d`, which matches every Unicode digit. Against what
# `format_number_sql` accepted before, it drops the `0x`/`0b`/`0o` prefixes and `Float64`'s hex floats
# (`"0x1p4"`), which `_NON_DECIMAL_PREFIX` names in the refusal, and a space between the sign and the
# digits (`"+ 1"`), which Julia's integer parser allows and no engine's numeric input does.
const _BASE10_NUMBER = r"^[+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$"
const _NON_DECIMAL_PREFIX = r"^[+-]?0[xXbBoO]"

is_base10_number(value::AbstractString)::Bool = occursin(_BASE10_NUMBER, strip(value))
has_non_decimal_prefix(value::AbstractString)::Bool = occursin(_NON_DECIMAL_PREFIX, strip(value))

function format_number_sql(value::Bool)
  # Bool <: Integer in Julia, so without this overload `true` would be returned as-is
  # and LibPQ would serialize it as 'true', which PostgreSQL rejects for integer columns.
  return Int(value)  # true → 1, false → 0
end
function format_number_sql(value::Integer)
  return value
    # return string(value)    
end
function format_number_sql(value::Union{Missing, Nothing})
    return missing
end
# The text of the fewest digits, from 15 up, that reads back as the same `Float64` (`0.1`, where `%.17g` gives
# `0.10000000000000001`): the decimal the caller wrote, for a value an engine stores or compares as an exact decimal. In
# `%g`'s layout, as `format_number_sql`'s, so `1234567.89` gains no exponent. A whole number below 1e17
# keeps `format_number_sql`'s digits: an integer column takes `1000000000000000`, not `1e+15`. From there up that text has
# an exponent too, and 17 digits (`1e23` was `9.9999999999999992e+22`).
function float_decimal_text(value::Float64)::String
  isinteger(value) && abs(value) < 1e17 && return format_number_sql(value)
  s = @sprintf("%.15g", value)
  tryparse(Float64, s) === value && return s   # `nothing` where rounding passed the largest double
  s = @sprintf("%.16g", value)
  tryparse(Float64, s) === value && return s
  return format_number_sql(value)
end
# A narrower float as the `Float64` its shortest text spells (`1.1f0` is 1.1, not its widened 1.100000023841858).
float_decimal_value(value::Union{Float16, Float32})::Float64 = isfinite(value) ? parse(Float64, string(value)) : Float64(value)

function format_number_sql(value::Union{Float16, Float32, Float64}) # TODO: @sprintf is necessary?
  # Use @sprintf to avoid scientific notation and ensure full precision
  return @sprintf("%.17g", value)
end
# #2054: the text a write binds for a `FloatField` (`_write_formatter`): the shortest one that reads back as the same
# `Float64`, `0.1` where `%.17g` gives `0.10000000000000001`. `%.17g` was a quarter of `bulk_update`'s CPU. A whole number
# below 1e17 keeps the digits it had, and `-0.0` its sign. A narrower float is widened first, as `%.17g` widened it, so the
# stored double is the one it was. Only for a float column: a decimal column stores the text it is sent. Anything but a float is `format_number_sql`'s.
function format_float_sql(value::Float64)::String
  (isinteger(value) && abs(value) < 1e17) || return string(value)
  return iszero(value) && signbit(value) ? "-0" : string(unsafe_trunc(Int64, value))
end
format_float_sql(value::Union{Float16, Float32}) = format_float_sql(Float64(value))
format_float_sql(value) = format_number_sql(value)
function format_number_sql(value::AbstractString)
  # `String`, not `string` — same reason as `format_uuid_sql` (#598). Safe either way today, since
  # everything below is `occursin`/`tryparse`; normalised so the family has one spelling.
  value = value |> String |> strip
  isempty(value) && throw(InvalidValueError("The value is empty and cannot be used as a number", :format))

  if occursin(r"^[+-]?[0-9]+,[0-9]+$", value)
    throw(InvalidValueError("Does you want to use ',' as decimal separator? Please use '.' instead.", :format))
  end
  # Base 10 only (#773). The parsers below take `0x`/`0b`/`0o` (and `Float64` hex floats), and this
  # formatter returns the TEXT, not the parsed value — so `"0x10"` was validated as 16 and bound as
  # the string '0x10'. Django's `int(str)` / `Decimal(str)` refuse the prefixes; so does PormG.
  if has_non_decimal_prefix(value)
    throw(InvalidValueError("The value uses a non-decimal prefix (0x, 0b or 0o). Write the number in base 10.", :format))
  end
  is_base10_number(value) || throw(InvalidValueError("The value is not a valid number", :format))

  # try integer first
  if (i = tryparse(Int64, value)) !== nothing
    return value
  # then float
  elseif (f = tryparse(Float64, value)) !== nothing
    isfinite(f) || throw(InvalidValueError("Non-finite numeric values are not supported. Please use a finite numeric value instead.", :range))
    return value
  else
    throw(InvalidValueError("The value is not a valid number", :format))
  end
end
function format_number_sql(value::AbstractArray)
  arrayref::Vector{Union{String, Integer, Missing}} = []
  for v in value
    # Ensure nested strings (like SubString) are converted to String or Integer as required by the
    # Union. #612: `String`, not `string` — the scalar arm above already spells it that way, and
    # `string` is the identity for a `LazyString` (#598). No live bug either way today, because the
    # scalar arm returns a `SubString` and the Union slot's `convert` rescues it; the point is that
    # the next formatter copied from here inherits the right spelling.
    res = v |> format_number_sql
    push!(arrayref, res isa AbstractString ? String(res) : res)
  end
  # return string("(", join(arrayref, ","), ")")
  return arrayref
end
function format_number_sql(value::Decimals.Decimal)
  try
    return string(value)
  catch e
    @error "Failed to format a Decimals.Decimal value" exception=e
    throw(e)
  end
end

# #949: the guard was `value in [0, 1] == false`, a chained comparison (`in` and `==` share a
# precedence level) whose second link is always false — so it never fired, and every integer but 1
# bound `false`: `filter("is_active" => 5)` silently returned the inactive rows.
function format_bool_sql(value::Integer)
    value in (0, 1) || throw(InvalidValueError("A boolean value must be true, false, 0 or 1. Got another integer.", :range))
    return value == 1
end
function format_bool_sql(value::Union{Missing, Nothing})
    return missing
end
function format_bool_sql(value::Bool)
    return value
end
# #1290: every other formatter refuses a type it has no method for as a typed `InvalidValueError`,
# which each funnel locates; this one raised a raw `MethodError` naming no field, from a write and a
# filter alike. A string is refused too: `"true"`/`"t"` are spellings, not booleans.
function format_bool_sql(value)
    throw(InvalidValueError("A boolean value must be true, false, 0 or 1. Got a $(typeof(value)).", :type))
end

"""
    _bool_of_text(s) -> Union{Bool, Nothing}

The one reading of a boolean's text (#1956), for a `BooleanField`'s `default=`, a catalog boolean
default (after the SQLite and MySQL catalog cleaners) and a boolean array element: Django's set,
`BooleanField.to_python`'s. `"true"`, `"t"` (any case) and the exact `"1"` are `true`; `"false"`,
`"f"` (any case) and the exact `"0"` are `false`; anything else is `nothing`, refused by the caller:
`"01"`, `" true"`, `"yes"`. A write and a filter take no text at all (`format_bool_sql`).
"""
function _bool_of_text(s::AbstractString)::Union{Bool, Nothing}
  (s == "1" || _ascii_lower_is(s, "true") || _ascii_lower_is(s, "t")) && return true
  (s == "0" || _ascii_lower_is(s, "false") || _ascii_lower_is(s, "f")) && return false
  return nothing
end
# `s` equal to `word` (lowercase ASCII) in any ASCII case. Not `lowercase(s) == word`, which also folds a
# non-ASCII letter that lowercases to an ASCII one (the Kelvin sign `K`, `İ`).
_ascii_lower_is(s::AbstractString, word::String)::Bool =
  ncodeunits(s) == ncodeunits(word) && isascii(s) && lowercase(s) == word

# The years a date and a timestamp may have (#2035), on every engine: 1 to 9999, which is Python's range, so Django's too.
# Outside it SQLite stored a text it could not read back as a date nor sort with the others, and PostgreSQL refused some of
# them with a server error that names no field. Checked where a value is written or compared, never where a stored one is
# read. As two comparisons of dates, since a bulk write asks it of every row.
const _FIRST_DATE = Date(1, 1, 1)
const _LAST_DATE = Date(9999, 12, 31)
_date_in_range(d::Date)::Bool = _FIRST_DATE <= d <= _LAST_DATE
_date_in_range(d::DateTime)::Bool = _date_in_range(Date(d))
# A `ZonedDateTime` given for a date is its own calendar date; for a timestamp, its instant in UTC (`_utc_in_range`).
_date_in_range(d::ZonedDateTime)::Bool = _date_in_range(Date(d))
_utc_in_range(d::DateTime)::Bool = _date_in_range(d)
_utc_in_range(d::ZonedDateTime)::Bool = _date_in_range(d.utc_datetime)
const _DATE_YEAR_MESSAGE = "The date's year is outside 1 to 9999."
const _DATETIME_YEAR_MESSAGE = "The datetime's year, in UTC, is outside 1 to 9999."
@noinline _refuse_date_year() = throw(InvalidValueError(_DATE_YEAR_MESSAGE, :range))
# A literal in an expression (`Value(Date(…))`, a `Case` branch), checked where a server engine binds it: no column's formatter
# sees it. On SQLite its text is written by the two formatters below, which refuse the same years.
_check_literal_year(v::Date)::Date = _date_in_range(v) ? v : _refuse_date_year()
_check_literal_year(v::Union{DateTime, ZonedDateTime}) = _utc_in_range(v) ? v : _refuse_datetime_year()
# A text written like a date, or like a timestamp, but for a year of more than four digits or a negative one:
# `string(Date(12024, 5, 6))`. No grammar here takes it, so this only tells a year out of range from a text that is no date.
const _FAR_YEAR_DATE = r"^(?:-[0-9]{4,}|\+?[1-9][0-9]{4,})-[0-9]{1,2}-[0-9]{1,2}\z"
const _FAR_YEAR_TIMESTAMP = r"^(?:-[0-9]{4,}|\+?[1-9][0-9]{4,})-[0-9]{1,2}-[0-9]{1,2}(?:[T ][0-9:.,Z+ -]*)?\z"
_names_far_date(s::String)::Bool = occursin(_FAR_YEAR_DATE, s)
_names_far_timestamp(s::String)::Bool = occursin(_FAR_YEAR_TIMESTAMP, s)

function format_date_sql(value::Date)
  _date_in_range(value) || _refuse_date_year()
  return string(value)
end
function format_date_sql(value::Union{Missing, Nothing})
    return missing
end
function format_date_sql(value::DateTime)
  return format_date_sql(Date(value))
end
function format_date_sql(value::ZonedDateTime)
  return format_date_sql(Date(value))
end
function format_date_sql(value::AbstractString)
  # `occursin` and `Date` both accept any `AbstractString`, so this method never had the #598
  # dispatch bug — but it returned the ARGUMENT, so the caller's string type reached the parameter
  # binder while the four sibling arms above all returned a `String`. `String(...)` on the way out
  # makes this arm agree with them. (Since #1954 the text returned is the date's own, `string(::Date)`.)
  #
  # Narrow on purpose: this is about THIS function's arms agreeing, not a family-wide contract.
  # `format_number_sql` still returns the `SubString` its `strip` produces, and `format_text_sql`
  # returns its argument verbatim — both deliberate, both on hotter paths, and neither feeds a
  # downstream regex. Widening either is a separate change with a separate justification.
  #
  # #1954: the shape is Django's `parse_date` (`_date_of_text`), and the text bound is the date's own
  # (`string(::Date)`), so `"2024-1-5"` is stored and compared as `"2024-01-05"`, as SQLite keeps a date.
  d = _date_of_text(String(value))
  d isa Date && return format_date_sql(d)
  _names_far_date(String(value)) && _refuse_date_year()
  d === :range &&
    throw(InvalidValueError("The date is invalid: it is not a calendar date in the format YYYY-MM-DD", :format))
  throw(InvalidValueError("The date is invalid", :format))
end

# A date string's shape, its fields captured: Django's `parse_date` (#1954), a four-digit year and a one- or
# two-digit month and day, as `DateTimeField`'s grammar reads a date (#1927). `[0-9]`, not `\d` (#1898); `\z`, not
# `$`, which matches before a final newline.
const _DATE_TEXT = r"^([0-9]{4})-([0-9]{1,2})-([0-9]{1,2})\z"

"""
    _date_of_text(s) -> Union{Date, Symbol}

The one reading of a date string (#1954): a write's and a filter's (`format_date_sql`), a `DateField`'s
`default=` and a catalog date default (`normalize_date_default`), a date array element, and SQLite's
reader of the stored text (`Dialect._parse_sqlite_date`). It returns the `Date`, or why it has none:
`:format` for a string that is not `yyyy-m-d`, `:range` for a month or a day out of range (`2024-02-30`).
"""
function _date_of_text(s::String)::Union{Date, Symbol}
  m = match(_DATE_TEXT, s)
  m === nothing && return :format
  return try
    Date(parse(Int, m.captures[1]), parse(Int, m.captures[2]), parse(Int, m.captures[3]))
  catch e
    (e isa InterruptException || e isa StackOverflowError) && rethrow()
    e isa ArgumentError || rethrow()
    :range
  end
end
function format_date_sql(value)
  throw(InvalidValueError("The date must be a Date, DateTime, ZonedDateTime or a string in the format YYYY-MM-DD", :type))
end

"""
    format_time_sql(value) -> Union{String, Missing, Vector{String}}

`TimeField`'s formatter (#1904): a `Dates.Time`, or a time-of-day string in Django's `parse_time` shape (#1954:
one- or two-digit hour, minute and second, the seconds optional, up to nine fraction digits after `.` or `,`,
ASCII only), written as the text `string(::Time)` gives, so
`"9:30"`, `"09:30"` and `"09:30:00.000"` are all `"09:30:00"`, and `format_time_sql(string(t)) ==
string(t)` for every `t`. `nothing`/`missing` is `missing`, and an array is mapped. Anything else is
refused with `InvalidValueError`: a number or a `Bool` (no unit, #885: `Time(5)` reads 5 as the hour),
a date or a timestamp, an unparsable string.

The one rule for a time value: a write's check (`_validate_time_value`) calls it, and every filter
position reaches it through the column's formatter, so a filter compares what a write stores. Before,
`TimeField` rode `format_text_sql`, which passed a string through as typed: SQLite, which keeps a time as
text, then stored `"9:30"` and compared `'9:30' > '10:00:00'` character by character.

One method over an unspecialized value (`Base.@nospecializeinfer`), so `apply_formatter`'s arm for it is
a call into one compiled body, not a body per value type the filter walk names (#1843).
"""
@noinline Base.@nospecializeinfer function format_time_sql(@nospecialize(value))
  value isa Dates.Time && return string(value::Dates.Time)
  value isa String && return _format_time_text(value::String)
  value isa SubString{String} && return _format_time_text(String(value::SubString{String}))
  value isa AbstractString && return _format_time_text(_string_other(value))
  (value === nothing || value === missing) && return missing
  value isa AbstractArray && return _format_time_array(value)
  return _refuse_time_type(value)
end

# A time string's shape, its fields captured: Django's `parse_time` (#1954), one or two digits for the hour, the
# minute and the second, the seconds optional, a `.` or a `,` before the fraction; with PormG's checks on top. The
# fraction takes up to nine digits, a `Time`'s nanoseconds (Django keeps six, microseconds; PormG never truncates
# what it stores). `[0-9]`, not `\d`, which under Julia's PCRE (UCP) matches every Unicode decimal digit (#1898).
# It ends at `\z`, not `$`, which also matches before a final newline: the fields are read from the captures, so
# with `$` `"09:30\n"` became 09:30 where `Time(::String)` refused it.
const _TIME_TEXT = r"^([0-9]{1,2}):([0-9]{1,2})(?::([0-9]{1,2})(?:[.,]([0-9]{1,9}))?)?\z"
# `_TIME_TEXT` in words, for the refusals of a text it does not take (#1966): a write's or a filter's
# (`_format_time_text`) and a `TimeField(default=)`'s (`normalize_time_default`). Before #1966 the write said
# "HH:MM, HH:MM:SS or HH:MM:SS.fffffffff", which #1954 made wrong (`"9:5"` is a time).
const _TIME_GRAMMAR_TEXT = "h:m[:s[.f]]: hours, minutes and seconds of one or two digits, the seconds optional, " *
                           "and up to nine fraction digits after \".\" or \",\""
# No example times in it: a refusal never repeats the caller's text (`test_time_filter_1904.jl`), and an example such
# as `09:30` would read as if it did.

# `_time_of_text`'s first step, not a second parser: the common form, `HH:MM:SS` with an optional fraction of one to nine
# digits, read from its bytes. Every PostgreSQL `time` cell is one (#2004), and the pattern's match doubled the read of a
# column of whole seconds under Postgres.jl. `nothing` for any other text, which the pattern decides;
# `test_pg_time_read_2004.jl` holds the two to one answer.
_time_digit(b::UInt8)::Int = Int(b) - 48
function _time_of_common_text(s::String)::Union{Dates.Time,Symbol,Nothing}
  c = codeunits(s)
  n = length(c)
  (n == 8 || 10 <= n <= 18) || return nothing
  @inbounds begin
    (_is_ascii_digit(c[1]) && _is_ascii_digit(c[2]) && c[3] == 0x3a && _is_ascii_digit(c[4]) && _is_ascii_digit(c[5]) && c[6] == 0x3a &&
     _is_ascii_digit(c[7]) && _is_ascii_digit(c[8])) || return nothing
    h, mi, se = 10 * _time_digit(c[1]) + _time_digit(c[2]), 10 * _time_digit(c[4]) + _time_digit(c[5]), 10 * _time_digit(c[7]) + _time_digit(c[8])
    ns = 0
    if n > 8
      (c[9] == 0x2e || c[9] == 0x2c) || return nothing
      for i in 10:n
        _is_ascii_digit(c[i]) || return nothing
        ns = 10 * ns + _time_digit(c[i])
      end
      for _ in n:17
        ns *= 10
      end
    end
  end
  (h <= 23 && mi <= 59 && se <= 59) || return :range
  return Dates.Time(Dates.Nanosecond(ns + 1_000_000_000 * (se + 60 * (mi + 60 * h))))
end

# The fields are read here rather than by `Dates.Time(::String)`, which takes at most three fraction digits: a
# `Time` holds nanoseconds, and `string(::Time)` writes up to nine, so `format_time_sql(string(t))` is `string(t)`
# for every `t`. `Dates.Time(h, m, s, ms, µs, ns)` checks each range, so `"25:99"` and `"24:00"` are refused (a
# `Time` has no 24:00, though PostgreSQL's TIME has).
#
# The one reading of a time string, for the write and filter rule below and for SQLite's reader of the stored
# text (`Dialect._parse_sqlite_time`, #1910), so a value a write stores always reads back. It returns the `Time`,
# or why it has none: `:format` for a string that is not `h:m[:s[.f…]]` (`.` or `,`), `:range` for a field out of range.
function _time_of_text(s::String)::Union{Dates.Time,Symbol}
  common = _time_of_common_text(s)
  common === nothing || return common
  m = match(_TIME_TEXT, s)
  m === nothing && return :format
  fraction = m.captures[4]
  # Scaled to nanoseconds by arithmetic, not through `rpad`: its `repeat` call had no compiled target in a trimmed image
  # (`_ms` in ext/PormGPostgresExt.jl, #1614), and every PostgreSQL `time` is read here since #2004.
  ns = fraction === nothing ? 0 : parse(Int, fraction) * 10^(9 - ncodeunits(fraction))
  seconds = m.captures[3]
  return try
    Dates.Time(parse(Int, m.captures[1]), parse(Int, m.captures[2]), seconds === nothing ? 0 : parse(Int, seconds),
               ns ÷ 1_000_000, (ns ÷ 1_000) % 1_000, ns % 1_000)
  catch e
    (e isa InterruptException || e isa StackOverflowError) && rethrow()
    e isa ArgumentError || rethrow()
    :range
  end
end

# #2005: whether a time value names a nanosecond that is not on a microsecond: a `Time`, or a text whose fraction has a
# nonzero digit past the sixth (`"10:20:30.123456000"` is exact). A text that is no time answers `false`, so the
# formatter refuses it with its own message. A fraction of six digits or fewer is not parsed.
_submicrosecond_time(t::Dates.Time)::Bool = Dates.nanosecond(t) != 0
function _submicrosecond_time(s::String)::Bool
  i = findlast(c -> c == '.' || c == ',', s)
  (i === nothing || ncodeunits(s) - i <= 6) && return false
  t = _time_of_text(s)
  return t isa Dates.Time && Dates.nanosecond(t) != 0
end

# The refusal, for the engines whose TIME keeps microseconds. `engine` names the one at hand; never the value (#971).
@noinline _refuse_submicrosecond_time(engine::String) = throw(InvalidValueError(
  "A time that is not a whole number of microseconds cannot be used on $(engine): its time columns keep microseconds, " *
  "so the rest would be rounded or lost with no error, and near midnight the column would hold 24:00:00. Cut it to microseconds " *
  "first (`trunc(t, Microsecond)`).", :type))

function _format_time_text(s::String)::String
  t = _time_of_text(s)
  t isa Dates.Time && return string(t)
  t === :format &&
    throw(InvalidValueError("invalid time format; expected a time of day as " * _TIME_GRAMMAR_TEXT, :format))
  # The constructor's own text names the field's value, so it is replaced, not kept (#971).
  throw(InvalidValueError("invalid time of day; hours run 0-23 and minutes and seconds 0-59", :format))
end

@noinline _string_other(@nospecialize(s))::String = String(s)

@noinline function _format_time_array(@nospecialize(values))::Vector{String}
  out = String[]
  for v in values
    r = format_time_sql(v)
    r isa String || throw(InvalidValueError("A time list must hold times or time strings, each one a single value", :type))
    push!(out, r)
  end
  return out
end

# Names the value's type, never the value (#971).
@noinline function _refuse_time_type(@nospecialize(value))
  type_name = string(nameof(typeof(value)))
  hint = value isa Bool ? " A Bool is no time of day." :
         value isa Real ? " A number has no unit here (`Time(5)` reads 5 as the hour): spell the time you mean, e.g. `Time(0, 0, 5)` or \"00:00:05\"." :
         ""
  throw(InvalidValueError("A time must be a Time or a time string such as \"09:30:00\"; the value has type $(type_name).$(hint)", :type))
end


# `DATETIME_FORMAT` compiled once, the format the canonical text is held to in the tests; the UTC zone is built once
# rather than per value.
const _DATETIME_DATEFORMAT = DateFormat(DATETIME_FORMAT)
const _DATETIME_UTC_TZ = TimeZone("UTC")

_is_ascii_digit(c::UInt8)::Bool = 0x30 <= c <= 0x39
function _ascii_number(cu, from::Int, n::Int)::Int
  v = 0
  for k in from:(from + n - 1)
    v = 10 * v + Int(cu[k] - 0x30)
  end
  return v
end

# ASCII whitespace: space, tab, newline, vertical tab, form feed, return. (Python's `\s` also takes `\x1c`-`\x1f` and any
# Unicode space; the write grammar takes these six.)
_is_ascii_space(c::UInt8)::Bool = c == 0x20 || 0x09 <= c <= 0x0d

# The zone a timestamp text's offset names (#1599 layer 7, #1694, #1927), the one TimeZones' parse built and the
# SQLite read has returned since: `tz"UTC"` for a zero offset (`+00`, `-00:00`, …), and `FixedTimeZone("UTC±hh:mm",
# offset)` otherwise, named as `±hh:mm` whatever the spelling (`+0530` and `+05:30` both name `UTC+05:30`). The name is
# copied byte by byte: `string("UTC", …)` went through `print_to_string`, which makes dynamic calls a trimmed image has
# no code for. `Z` is its own zone, `FixedTimeZone("Z", 0)`, built by the callers.
function _offset_zone(negative::Bool, hours::Int, minutes::Int)::FixedTimeZone
  (hours == 0 && minutes == 0) && return _DATETIME_UTC_TZ
  name = Vector{UInt8}(undef, 9)
  name[1], name[2], name[3] = UInt8('U'), UInt8('T'), UInt8('C')
  name[4] = negative ? UInt8('-') : UInt8('+')
  name[5], name[6] = UInt8('0') + UInt8(hours ÷ 10), UInt8('0') + UInt8(hours % 10)
  name[7] = UInt8(':')
  name[8], name[9] = UInt8('0') + UInt8(minutes ÷ 10), UInt8('0') + UInt8(minutes % 10)
  return FixedTimeZone(String(name), (hours * 3600 + minutes * 60) * (negative ? -1 : 1))
end

# Whether the fields make a `DateTime`, by `Dates.validargs(DateTime, …)`'s rules: month 1-12, a day of that month,
# hour 0-23 (or 24 with nothing after it, the next day's midnight), minute and second 0-59, millisecond 0-999. Written
# out rather than called: `validargs` builds its refusal's message (`"Month: 13 out of range (1:12)"`) through
# `print_to_string`, which a trimmed image has no code for, so a field out of range would abort a trimmed binary where
# the JIT raises `InvalidValueError`. `test/unit/test_timestamp_parser.jl` compares the two over a grid.
function _datetime_fields_valid(y::Int, m::Int, d::Int, H::Int, M::Int, S::Int, ms::Int)::Bool
  1 <= m <= 12 || return false
  1 <= d <= Dates.daysinmonth(y, m) || return false
  (0 <= H < 24 || (H == 24 && M == 0 && S == 0 && ms == 0)) || return false
  return 0 <= M < 60 && 0 <= S < 60 && 0 <= ms < 1000
end

# What `parse_timestamp_text` read. `status` is `_TS_OK`, `_TS_FORMAT` (not the grammar's shape), `_TS_RANGE` (an
# offset whose hour passes 23 or whose minute passes 59) or `_TS_FIELDS` (the shape, but a date or time no `DateTime`
# holds: `2009-02-30`, `25:00`); the other slots are meaningful only for `_TS_OK`. `zone` is `_TS_NAIVE`, `_TS_Z` or
# `_TS_OFFSET`.
const _TS_OK = 0x00
const _TS_FORMAT = 0x01
const _TS_RANGE = 0x02
const _TS_FIELDS = 0x03
const _TS_NAIVE = 0x00
const _TS_Z = 0x01
const _TS_OFFSET = 0x02
struct TimestampText
  status::UInt8
  local_time::DateTime
  zone::UInt8
  negative::Bool
  hours::Int
  minutes::Int
end
TimestampText(status::UInt8) = TimestampText(status, DateTime(0), _TS_NAIVE, false, 0, 0)

# Why a text was refused, one sentence per status (#1929), shared by the write's `InvalidValueError`
# (`validate_timezone`) and a `DateTimeField(default = …)`'s `FieldValidationError` (`normalize_datetime_default`).
# None quotes the text (#971): the caller names the field, and a bound value can be a secret. Constant strings, so a
# trimmed image prints them without formatting anything (#1599 layer 7).
const _TS_SHAPE_MESSAGE = "Not a timestamp PormG reads: expected `yyyy-mm-dd`, optionally followed by `T` or a " *
  "space and `HH:MM[:SS[.fraction]]`, then optionally `Z` or a UTC offset `±hh`, `±hhmm` or `±hh:mm` (Django's " *
  "`parse_datetime`; see Timestamp strings in the Fields documentation)."
const _TS_RANGE_MESSAGE = "The UTC offset is out of range: its hours run 0-23 and its minutes 0-59."
const _TS_FIELDS_MESSAGE = "The date or time does not exist: the month runs 1-12, the day to the last of its month, " *
  "the hour 0-23 (24:00:00 is the next day's midnight), the minutes and seconds 0-59."

# The message and the `InvalidValueError` kind for a refused status: an offset out of range is `:range`, a text that
# is not the shape or names no date `:format`.
_timestamp_refusal_message(status::UInt8)::String =
  status == _TS_RANGE ? _TS_RANGE_MESSAGE : status == _TS_FIELDS ? _TS_FIELDS_MESSAGE : _TS_SHAPE_MESSAGE
_timestamp_refusal_kind(status::UInt8)::Symbol = status == _TS_RANGE ? :range : :format

# 1 or 2 ASCII digits from `i`: their value and the index after them, or `(0, 0)` when `i` is no digit.
function _one_or_two_digits(cu, i::Int, n::Int)::Tuple{Int, Int}
  (i <= n && _is_ascii_digit(cu[i])) || return (0, 0)
  (i + 1 <= n && _is_ascii_digit(cu[i + 1])) || return (Int(cu[i] - 0x30), i + 1)
  return (_ascii_number(cu, i, 2), i + 2)
end

"""
    parse_timestamp_text(s::String) -> TimestampText

The WRITE side's timestamp grammar (#1927): what a caller's string may spell, on every engine, for a `DateTimeField`
value, filter value or default. The reference is Django's `parse_datetime` regex (`django/utils/dateparse.py`):

    (?P<year>\\d{4})-(?P<month>\\d{1,2})-(?P<day>\\d{1,2})
    [T ](?P<hour>\\d{1,2}):(?P<minute>\\d{1,2})
    (?::(?P<second>\\d{1,2})(?:[.,](?P<microsecond>\\d{1,6})\\d{0,6})?)?
    \\s*(?P<tzinfo>Z|[+-]\\d{2}(?::?\\d{2})?)?\$

or a date alone, as Django's `parse_date` regex reads it (`\\d{4}-\\d{1,2}-\\d{1,2}\$`), at midnight. On top of it:
- digits are ASCII digits, and the whitespace before the offset ASCII whitespace (#1898): Python's `\\d` and `\\s` take
  any Unicode digit or space;
- the fraction (1 to 12 digits) is truncated to milliseconds, `DateTime`'s precision; Django keeps six digits;
- an offset's hour runs 0-23 and its minute 0-59 (#79: `+25:00` names no instant; Django's regex takes `+99:99`),
  else `_TS_RANGE`;
- the fields are checked by `Dates.validargs`' rules (`_datetime_fields_valid`), so `T24:00:00` is the next day's
  midnight and year `0000` is a year, where Python's `datetime` refuses both (the callers refuse the year, #2035); fields no `DateTime` holds are
  `_TS_FIELDS`. The offset is checked first, so a text with both faults is `_TS_RANGE`.

A text with no offset is naive: the caller reads it as UTC. Read byte by byte at concrete types, with no regex and no
TimeZones parse, so a `juliac --trim` image runs it (#1599 layer 7) and a package that invalidates TimeZones' parse
invalidates nothing here (#1802, #1853). A Django regex match is greedy, and no field can be followed by a digit, so
the greedy read here takes exactly the texts the regex takes. `test/unit/test_timestamp_parser.jl` compares both.
"""
function parse_timestamp_text(s::String)::TimestampText
  cu = codeunits(s)
  n = length(cu)
  bad = TimestampText(_TS_FORMAT)
  n >= 8 || return bad
  for k in 1:4
    _is_ascii_digit(cu[k]) || return bad
  end
  y = _ascii_number(cu, 1, 4)
  cu[5] == UInt8('-') || return bad
  m, i = _one_or_two_digits(cu, 6, n); i == 0 && return bad
  (i <= n && cu[i] == UInt8('-')) || return bad
  d, i = _one_or_two_digits(cu, i + 1, n); i == 0 && return bad
  if i > n   # a date alone, at midnight
    _datetime_fields_valid(y, m, d, 0, 0, 0, 0) || return TimestampText(_TS_FIELDS)
    return TimestampText(_TS_OK, DateTime(y, m, d), _TS_NAIVE, false, 0, 0)
  end
  (cu[i] == UInt8('T') || cu[i] == UInt8(' ')) || return bad
  H, i = _one_or_two_digits(cu, i + 1, n); i == 0 && return bad
  (i <= n && cu[i] == UInt8(':')) || return bad
  M, i = _one_or_two_digits(cu, i + 1, n); i == 0 && return bad
  S = 0
  ms = 0
  if i <= n && cu[i] == UInt8(':')
    S, i = _one_or_two_digits(cu, i + 1, n); i == 0 && return bad
    if i <= n && (cu[i] == UInt8('.') || cu[i] == UInt8(','))
      i += 1
      from = i
      while i <= n && _is_ascii_digit(cu[i])
        i += 1
      end
      1 <= i - from <= 12 || return bad
      for k in 0:2   # the first three digits, padded with zeros: milliseconds, the rest truncated
        ms = 10 * ms + (from + k < i ? Int(cu[from + k] - 0x30) : 0)
      end
    end
  end
  while i <= n && _is_ascii_space(cu[i])
    i += 1
  end
  zone, negative, hours, minutes = _TS_NAIVE, false, 0, 0
  if i <= n
    c = cu[i]
    if c == UInt8('Z')
      i == n || return bad
      zone = _TS_Z
    elseif c == UInt8('+') || c == UInt8('-')
      negative = c == UInt8('-')
      rest = n - i   # the bytes after the sign: `hh`, `hhmm` or `hh:mm`
      (rest == 2 || rest == 4 || rest == 5) || return bad
      (_is_ascii_digit(cu[i + 1]) && _is_ascii_digit(cu[i + 2])) || return bad
      hours = _ascii_number(cu, i + 1, 2)
      if rest == 4
        (_is_ascii_digit(cu[i + 3]) && _is_ascii_digit(cu[i + 4])) || return bad
        minutes = _ascii_number(cu, i + 3, 2)
      elseif rest == 5
        (cu[i + 3] == UInt8(':') && _is_ascii_digit(cu[i + 4]) && _is_ascii_digit(cu[i + 5])) || return bad
        minutes = _ascii_number(cu, i + 4, 2)
      end
      zone = _TS_OFFSET
    else
      return bad
    end
  end
  (hours > 23 || minutes > 59) && return TimestampText(_TS_RANGE)
  _datetime_fields_valid(y, m, d, H, M, S, ms) || return TimestampText(_TS_FIELDS)
  return TimestampText(_TS_OK, DateTime(y, m, d, H, M, S, ms), zone, negative, hours, minutes)
end

# The value a parsed text names: a `ZonedDateTime` in the offset's zone (`_offset_zone`, or `FixedTimeZone("Z", 0)`),
# or, for a naive text, the same wall time in UTC (the write's convention, Django's `USE_TZ`).
function _zoned_of(t::TimestampText)::ZonedDateTime
  tz = t.zone == _TS_Z ? FixedTimeZone("Z", 0) :
       t.zone == _TS_OFFSET ? _offset_zone(t.negative, t.hours, t.minutes) : _DATETIME_UTC_TZ
  return ZonedDateTime(t.local_time, tz)
end

"""
    read_zoned_timestamp(s::String) -> Union{Nothing, ZonedDateTime}

The SQLite READ side's zoned grammar (#1927), fixed-width: `yyyy-mm-dd`, `T` or one space, `HH:MM:SS`, an optional
`.` and 1 to 12 digits (truncated to milliseconds), then `Z`, `±hh:mm`, `±hhmm` or `±hh`, with an offset hour of 0-23
and minute of 0-59, and the fields valid for `DateTime`. The zone is `_zoned_of`'s: `tz"UTC"` for a zero offset,
`FixedTimeZone("Z", 0)` for `Z`, `FixedTimeZone("UTC±hh:mm", offset)` otherwise. `nothing` for any other text.

Every text it takes, `parse_timestamp_text` (the write) takes with the same instant, so a stored value reads back as
what a write of it would store. PormG's own text (`yyyy-mm-ddTHH:MM:SS.sss+00:00`) is one of them; Django's stored
SQLite text has no offset and is read by `Dialect._parse_sqlite_timestamp`'s naive arm. A stored text outside both
reads back as itself: the read never throws and never guesses (#1927 option (a)), so `…+25:00` is no longer read as a
shifted instant. At concrete types, with no TimeZones parse (#1599 layer 7, #1802, #1853).
"""
function read_zoned_timestamp(s::String)::Union{Nothing, ZonedDateTime}
  cu = codeunits(s)
  n = length(cu)
  n >= 20 || return nothing
  for k in (1, 2, 3, 4, 6, 7, 9, 10, 12, 13, 15, 16, 18, 19)
    _is_ascii_digit(cu[k]) || return nothing
  end
  (cu[5] == UInt8('-') && cu[8] == UInt8('-') && (cu[11] == UInt8('T') || cu[11] == UInt8(' ')) &&
   cu[14] == UInt8(':') && cu[17] == UInt8(':')) || return nothing
  i = 20
  ms = 0
  if cu[i] == UInt8('.')
    from = i + 1
    i = from
    while i <= n && _is_ascii_digit(cu[i])
      i += 1
    end
    1 <= i - from <= 12 || return nothing
    for k in 0:2
      ms = 10 * ms + (from + k < i ? Int(cu[from + k] - 0x30) : 0)
    end
  end
  i <= n || return nothing
  negative, hours, minutes = false, 0, 0
  c = cu[i]
  if c == UInt8('Z')
    i == n || return nothing
  elseif c == UInt8('+') || c == UInt8('-')
    negative = c == UInt8('-')
    rest = n - i
    (rest == 2 || rest == 4 || rest == 5) || return nothing
    (_is_ascii_digit(cu[i + 1]) && _is_ascii_digit(cu[i + 2])) || return nothing
    hours = _ascii_number(cu, i + 1, 2)
    if rest == 4
      (_is_ascii_digit(cu[i + 3]) && _is_ascii_digit(cu[i + 4])) || return nothing
      minutes = _ascii_number(cu, i + 3, 2)
    elseif rest == 5
      (cu[i + 3] == UInt8(':') && _is_ascii_digit(cu[i + 4]) && _is_ascii_digit(cu[i + 5])) || return nothing
      minutes = _ascii_number(cu, i + 4, 2)
    end
    (hours > 23 || minutes > 59) && return nothing
  else
    return nothing
  end
  y, m, d = _ascii_number(cu, 1, 4), _ascii_number(cu, 6, 2), _ascii_number(cu, 9, 2)
  H, M, S = _ascii_number(cu, 12, 2), _ascii_number(cu, 15, 2), _ascii_number(cu, 18, 2)
  _datetime_fields_valid(y, m, d, H, M, S, ms) || return nothing
  tz = c == UInt8('Z') ? FixedTimeZone("Z", 0) : _offset_zone(negative, hours, minutes)
  return ZonedDateTime(DateTime(y, m, d, H, M, S, ms), tz)
end

# Canonical UTC ISO-8601 form for DateTimeField values (issue #79): every equivalent
# instant collapses to ONE string (`yyyy-mm-ddTHH:MM:SS.sss+00:00`, = DATETIME_FORMAT),
# so SQLite's lexicographic TEXT comparison agrees with PostgreSQL's timestamptz instant
# comparison. Mirrors Django USE_TZ / Rails / SQLAlchemy. Idempotent.
#
# Written by hand for a year from 1 to 9999 (#1599 layer 7, #1694): `Dates.format` pads a field through `rpad` and
# `repeat(::Char, ::Int)` called from untyped code, which a trimmed image has no code for, so the full fixture
# entry's auto-filled timestamp raised `MissingCodeError` whenever one of its fields needed a leading zero. The text
# is the one `Dates.format` writes: each field zero-padded to its width (`yyyy`, `mm`, …, `sss`) and UTC's offset,
# `+00:00`. Any other year is refused: `Dates.format` keeps a year's last four digits, so year 12024 was written as 2024.
function _canonicalize_datetime_utc(value::ZonedDateTime)::String
  dt = value.utc_datetime
  _utc_in_range(dt) || _refuse_datetime_year()
  io = IOBuffer()
  _print_zero_padded(io, year(dt), 4); print(io, '-')
  _print_zero_padded(io, month(dt), 2); print(io, '-')
  _print_zero_padded(io, day(dt), 2); print(io, 'T')
  _print_zero_padded(io, hour(dt), 2); print(io, ':')
  _print_zero_padded(io, minute(dt), 2); print(io, ':')
  _print_zero_padded(io, second(dt), 2); print(io, '.')
  _print_zero_padded(io, millisecond(dt), 3)
  print(io, "+00:00")
  return String(take!(io))
end
# The rule a timestamp's text already has (`parse_timestamp_text`: a year of exactly four digits), for a value.
@noinline _refuse_datetime_year() = throw(InvalidValueError(_DATETIME_YEAR_MESSAGE, :range))

function _print_zero_padded(io::IOBuffer, v::Int, width::Int)
  for _ in (ndigits(v) + 1):width
    print(io, '0')
  end
  print(io, v)
  return nothing
end

function format_timezone_sql(value::AbstractString; format::AbstractString=DATETIME_FORMAT)
  # `::AbstractString`, not `::String` (#598). `split` returns `SubString`, so
  # `M.Race.objects.create("start_at" => split(line, ",")[2])` used to be a bare `MethodError`.
  # Widening here is only half of it — `validate_timezone` is typed too, and leaving it `::String`
  # just moves the same `MethodError` one frame down.
  return validate_timezone(value, format)
end
function format_timezone_sql(value::Union{Missing, Nothing})
    return missing
end
function format_timezone_sql(value::ZonedDateTime)
  return _canonicalize_datetime_utc(value)
end
function format_timezone_sql(value::DateTime)
  # A naive DateTime is interpreted as UTC (matches Django USE_TZ default).
  return _canonicalize_datetime_utc(ZonedDateTime(value, _DATETIME_UTC_TZ))
end
# The generic arm every sibling formatter already had and this one did not (#598): without it an
# unhandled value is a bare `MethodError`, outside the #231 taxonomy. Matches `format_duration_sql`,
# `format_uuid_sql`, `format_date_sql`, `format_json_sql` and `format_binary_sql`.
#
# THE WRITE PATH IS NOT WHAT THIS FIXES — `_validate_datetime_value` (`querybuilder/value_validation.jl`)
# tests `value isa AbstractString` before it calls the formatter and sends everything else to
# `_type_mismatch_error`, so a non-string never reached here on an insert or update. The arm earns
# its keep on the READ path, which has no such guard: `_format_filter_value` hands the raw filter
# value straight to the formatter, and `_locate_filter_refusal` locates an `InvalidValueError` while
# rethrowing everything else untouched. So `filter("start_at" => Date(2020,1,1))` on a DateTimeField
# used to surface a raw `MethodError` and now surfaces an `InvalidValueError` (#971). Same for
# `deletion.jl` and `many_to_many.jl`, which call `field.formatter` with no sanitization in front.
#
# The keyword is declared so `format_timezone_sql(x; format = …)` lands here too rather than being a
# `MethodError` again — nothing passes `format=` today, which is exactly why it would be missed.
function format_timezone_sql(value; format::AbstractString=DATETIME_FORMAT)
  throw(InvalidValueError("The datetime must be a ZonedDateTime, DateTime, or a string in the format $(format)", :type))
end

function format_yyyy_mm(value::AbstractString; ranged::Bool = true)
  # `::AbstractString`, not `::String` (#598). This is the `__@yyyy_mm` filter-value normaliser, so
  # `filter("date__@yyyy_mm" => split(period, ";")[1])` reaches it with a `SubString` — which used
  # to fall through to the generic arm below and be rejected as "not a String or Integer". Returns
  # the converted `String` rather than the argument, so the caller's type does not leak downstream.
  # Deliberately NOT stripped: widening the accepted SHAPE is a different change from widening the
  # accepted TYPE, and only the latter is a bug.
  #
  # #1091: the label must also BE a month. `"1991-13"` passed the shape and was bound wherever the
  # sargable rewrite does not run (a `DateTimeField`, `@in`), matching nothing; only the rewrite
  # refused it, by failing to build a `Date`. A month that does not exist is malformed, not out of
  # range, so it is refused under every operator. Year `0000` is the range half (#1088): no date bound
  # can express it, so an exact value refuses it, and a comparison binds it as the bound it is.
  # `[0-9]`, not `\d`: PCRE matches every Unicode digit with `\d` here, so `"١٩٩١-٠١"` passed the shape
  # and the byte slices below threw a raw `StringIndexError` (#1091 review).
  # `\z`, not `$`, which also matches before a final newline (#1948): `"1991-03\n"` passed, its month
  # read from the slices below, and the text with its newline was bound where no rewrite ran.
  # #1966: a one- or two-digit month, as a date's month is in Django's `parse_date` grammar (`"2024-1-5"` is a date,
  # #1954), and the label returned is always the two-digit one: on a `DateTimeField` and under `@in` it is bound and
  # compared as text against `to_char(…, 'YYYY-MM')`, which prints two digits, so `"2024-1"` is `"2024-01"`.
  s = String(value)
  occursin(r"^[0-9]{4}-[0-9]{1,2}\z", s) ||
    throw(InvalidValueError("The value is invalid, it must be in the format YYYY-MM", :format))
  month = parse(Int, s[6:end])
  1 <= month <= 12 ||
    throw(InvalidValueError("The value is not a valid YYYY-MM bucket: it is not a calendar month", :format))
  ranged && s[1:4] == "0000" &&
    throw(InvalidValueError("The year is out of the range a date bound can express (1-9999)", :range))
  return month < 10 ? string(s[1:4], "-0", month) : s
end
function format_yyyy_mm(value::Integer; ranged::Bool = true)
  value = string(value)
  length(value) == 6 ||
    throw(InvalidValueError("The value must be a 6-digit integer in the format YYYYMM or a string in the format YYYY-MM", :format))
  # Through the string arm, so `YYYYMM` gets the same month and year checks as `"YYYY-MM"` (#1091).
  return format_yyyy_mm(string(value[1:4], "-", value[5:6]); ranged = ranged)
end
function format_yyyy_mm(value; ranged::Bool = true)
  throw(InvalidValueError("The value must be a string or Integer in the format YYYY-MM or YYYYMM", :type))
end

# #579 — the right-hand side of a `__@quarter` / `__@quadrimester` comparison.
#
# These transforms extract a period NUMBER (1-4 and 1-3), so a value outside that range denotes no
# period at all and can never match. `@year` already refuses a value no date bound can express
# rather than building SQL that silently matches nothing (`_year_bucket_bounds`), and that is the
# precedent followed here: the whole point of #579 is that `filter("date__@quarter" => …)` used to
# accept ANY value — including `"abc"` — and return an empty result set with no error.
#
# Built on `format_number_sql` so the type ladder (Bool, Integer, Float, numeric string, array for
# `__@in`, `missing`) stays in ONE place and these add only the range. The raised type is
# `InvalidValueError`, matching the sibling transforms `@month` and `@day` exactly. #971 kept that
# family on `InvalidValueError` on the filter path too, and #988 moved `@year`'s own bounds there:
# a refused bound value is an `InvalidValueError` whichever function refuses it.
#
# #955: a `Bool` is refused before `format_number_sql` sees it. That formatter maps `true` to `1` on
# purpose (a numeric column given a flag), but no period is a flag: `"start_at__@hour" => true`
# silently meant 1 AM, and `@quarter => true` the first quarter.
#
# #1088: `ranged = false` keeps every check but the range. A malformed value — a `Bool`, a fraction,
# a word — is no value of the part, so it is refused whatever the operator (`:type` / `:format`). A
# whole number outside the part's range (`:range`) is refused only where it can be nothing but a
# mistake, and that is the operator's call, not the formatter's: `"date__@month" => 13` matches
# nothing, while `"date__@month__@lt" => 13` matches every row, which is the natural way to write a
# bound. See `unranged_formatter` and `QueryBuilder._format_filter_value`.
function _format_period_sql(value, lo::Int, hi::Int, label::String; ranged::Bool = true)
  (value isa Bool || (value isa AbstractArray && any(v -> v isa Bool, value))) &&
    throw(InvalidValueError("The value is a Bool, but the $(label) must be an integer from $(lo) to $(hi)", :type))
  # #1088 (review): a value `format_number_sql` has no method for — a `Time`, a `UUID`, a `Rational` —
  # is no value of the part, so it is refused as `:type` rather than escaping as a raw `MethodError`.
  formatted = try
    format_number_sql(value)
  catch e
    e isa MethodError && e.f === format_number_sql || rethrow()
    throw(InvalidValueError("The $(label) must be an integer from $(lo) to $(hi), not a $(typeof(value))", :type))
  end
  formatted isa AbstractArray && return [_format_period_sql(v, lo, hi, label; ranged = ranged) for v in formatted]
  (formatted === missing || formatted === nothing) && return formatted
  # A whole number too large for `Int` — a `BigInt`, `1e30`, a long digit string — is out of every
  # part's range rather than malformed, so it is `:range` like any other. A float is read as itself:
  # its `%.17g` text is `"3"` for `3.0` but `"1.0000000000000000e+30"` for `1e30`.
  s = string(formatted)
  n = formatted isa Integer ? formatted :
      value isa Decimals.Decimal ? _decimal_integer(value) :   # ahead of the float arm (#1120)
      value isa AbstractFloat ? (isfinite(value) && isinteger(value) ? BigInt(value) : nothing) :
      something(tryparse(Int, s), tryparse(BigInt, s), Some(nothing))
  n === nothing &&
    throw(InvalidValueError("The value is not a valid $(label); it must be an integer from $(lo) to $(hi)", :format))
  ranged && (n < lo || n > hi) &&
    throw(InvalidValueError("The value is not a valid $(label); it must be an integer from $(lo) to $(hi)", :range))
  # An unranged value still has to bind as an `Int`, so one outside `Int`'s own range is refused here
  # whatever the operator: no part reaches it, and `Int(…)` would throw a raw `InexactError`.
  typemin(Int) <= n <= typemax(Int) ||
    throw(InvalidValueError("The value is out of range for the $(label) part: it does not fit a 64-bit integer", :range))
  return Int(n)
end

# #1120 — the whole number a `Decimals.Decimal` holds, or `nothing` for a fraction, read from its
# coefficient and exponent. Neither float path works for one: a `Decimal` is an `AbstractFloat` with
# no `isinteger` of its own, so Base's answers `true` for `Decimal(0, 1, -30)` (1e-30), and `BigInt`
# or `Int` of a whole one parses its text, which raises for `3.0`. Trailing zeros are stripped one
# digit at a time, so a large negative exponent costs no more than the coefficient's length; a large
# positive one is capped at `10^20` rather than built, which is past `Int` and every part's range, the
# only thing a caller compares it with. Also read by `QueryBuilder._year_bucket_bounds`.
function _decimal_integer(x::Decimals.Decimal)::Union{BigInt, Nothing}
  c, q = BigInt(x.c), x.q
  iszero(c) && return big(0)
  while q < 0 && iszero(c % 10)
    c, q = c ÷ 10, q + 1
  end
  q < 0 && return nothing
  n = c * big(10)^min(q, 20)
  return isone(x.s) ? -n : n
end

format_quarter_sql(value; ranged::Bool = true) = _format_period_sql(value, 1, 4, "quarter"; ranged = ranged)
format_quadrimester_sql(value; ranged::Bool = true) = _format_period_sql(value, 1, 3, "quadrimester"; ranged = ranged)
# #636: the time-part transforms. `second` stops at 59 because the rendered SQL truncates to whole
# seconds on both engines; a leap second is not representable in either engine's timestamp type.
format_hour_sql(value; ranged::Bool = true) = _format_period_sql(value, 0, 23, "hour"; ranged = ranged)
format_minute_sql(value; ranged::Bool = true) = _format_period_sql(value, 0, 59, "minute"; ranged = ranged)
format_second_sql(value; ranged::Bool = true) = _format_period_sql(value, 0, 59, "second"; ranged = ranged)
# #636: the week parts. Week 53 exists in ISO years that start on a Thursday (or a leap year starting
# on a Wednesday); `@week_day` and `@iso_week_day` are both 1-based, they differ only in which day is 1.
format_week_sql(value; ranged::Bool = true) = _format_period_sql(value, 1, 53, "week"; ranged = ranged)
format_week_day_sql(value; ranged::Bool = true) = _format_period_sql(value, 1, 7, "week day"; ranged = ranged)
# #1070: the calendar parts that had no range, so `"date__@month" => 13` bound and matched nothing.
# `DOW` is PostgreSQL's 0 = Sunday … 6 = Saturday (SQLite's `%w` agrees); `DOY` reaches 366 in a leap year.
format_month_sql(value; ranged::Bool = true) = _format_period_sql(value, 1, 12, "month"; ranged = ranged)
format_day_sql(value; ranged::Bool = true) = _format_period_sql(value, 1, 31, "day"; ranged = ranged)
format_dow_sql(value; ranged::Bool = true) = _format_period_sql(value, 0, 6, "day of the week"; ranged = ranged)
format_doy_sql(value; ranged::Bool = true) = _format_period_sql(value, 1, 366, "day of the year"; ranged = ranged)
# #1091: `@year` had no formatter of its own, so its 1–9999 bound — the years a date bound can express,
# and SQLite's date functions read — ran only inside the `DateField` range rewrite
# (`_year_bucket_bounds`). Everywhere else (a `DateTimeField`, `@in`) it was `format_number_sql`, which
# bound `99999` and read `true` as `1`.
format_year_sql(value; ranged::Bool = true) = _format_period_sql(value, 1, 9999, "year"; ranged = ranged)

# #1070: the range-checking formatters above. Each one is a number with a range, so arithmetic over a
# part (`Extract("start_at", "HOUR") + 1`) is a plain number again — the range belongs to the part,
# not to what is computed from it (`_expression_formatter(::FExpression)`).
const PERIOD_FORMATTERS = (format_quarter_sql, format_quadrimester_sql, format_hour_sql,
                           format_minute_sql, format_second_sql, format_week_sql, format_week_day_sql,
                           format_month_sql, format_day_sql, format_dow_sql, format_doy_sql, format_year_sql)

# #1088: the same formatter with its range dropped and every other check kept — what a value bound by
# an operator other than `=` / `@in` goes through. The identity for a formatter that has no range.
# A closure rather than a sibling named function, because nothing names it: the message labels are
# taken from the formatter the column carries, before this is asked for.
unranged_formatter(f) = f in PERIOD_FORMATTERS || f === format_yyyy_mm ? (v -> f(v; ranged = false)) : f

# #1599 layer 3: the formatter functions `Models` defines and a value is handed to. Every one a field
# constructor stores in a `formatter::Function` slot (an `ArrayField`'s `ArrayFormatter` is a struct,
# matched by type), the network filter's `format_inet_network_sql`, and the date-part formatters a
# filter transform takes. `apply_formatter` has one arm per member; `test_trim_shape_pins.jl` fails
# when a field type stores a formatter that is not here, or when a member has no arm.
# Not here, because they are defined after `Models` and it cannot name them: the query builder's
# `format_pattern_text_sql`/`format_pattern_number_sql`, `Dialect._format_mysql_duration`, and the
# `CArray` closure `value_formatter` builds. They take `apply_formatter`'s open arm, so a caller that
# hands one over walks it first.
#
# `format_float_sql` is the one member no slot stores: a write asks for it in place of a `FloatField`'s own (#2054).
const FIELD_FORMATTERS = (identity, format_number_sql, format_float_sql, format_text_sql, format_bool_sql, format_date_sql,
                          format_time_sql, format_timezone_sql, format_binary_sql, format_duration_sql, format_uuid_sql,
                          format_json_sql, format_tsvector_sql, format_inet_sql, format_inet_unpacked_sql,
                          format_cidr_sql, format_inet_network_sql)

"""
    apply_formatter(f, value, ranged::Bool = true)

`f(value)` for a formatter `f`, with the call made at `f`'s concrete type (#1599 layer 3).

A field's `formatter` slot is typed `Function`, so `field.formatter(value)` dispatches at run time,
and in a `juliac --trim` build it finds nothing compiled for a target the verifier could not see.
This walks `f` over PormG's own formatters, so each call is resolved, and for a value of a concrete
type the whole call is static; a call INTO it with an untyped value is still one dynamic dispatch, on
the value. With `ranged = false` a date-part formatter (`PERIOD_FORMATTERS`) and
`format_yyyy_mm` drop their range, as [`unranged_formatter`](@ref) does; every other formatter ignores
it. Any other callable, such as a formatter a user passes to `Extract` or `ToChar`, is called as
before, through one dynamic call. Returns and raises exactly what the direct call does.
"""
@noinline function apply_formatter(@nospecialize(f), value, ranged::Bool = true)
  # The slot formatters, most common first. `isa typeof(g)` narrows `f` to `g`'s singleton type.
  f isa typeof(format_number_sql) && return format_number_sql(value)
  f isa typeof(format_float_sql) && return format_float_sql(value)
  f isa typeof(format_text_sql) && return format_text_sql(value)
  f isa typeof(format_date_sql) && return format_date_sql(value)
  f isa typeof(format_time_sql) && return format_time_sql(value)   # #1904: one unspecialized body (#1843)
  f isa typeof(format_timezone_sql) && return format_timezone_sql(value)
  f isa typeof(format_bool_sql) && return format_bool_sql(value)
  f isa typeof(format_uuid_sql) && return format_uuid_sql(value)
  f isa typeof(format_json_sql) && return format_json_sql(value)
  f isa typeof(format_duration_sql) && return format_duration_sql(value)
  f isa typeof(format_binary_sql) && return format_binary_sql(value)
  f isa typeof(format_tsvector_sql) && return format_tsvector_sql(value)
  f isa typeof(format_inet_sql) && return format_inet_sql(value)
  f isa typeof(format_inet_unpacked_sql) && return format_inet_unpacked_sql(value)
  f isa typeof(format_cidr_sql) && return format_cidr_sql(value)
  f isa typeof(format_inet_network_sql) && return format_inet_network_sql(value)
  f isa typeof(identity) && return identity(value)
  f isa ArrayFormatter && return f(value)
  # The date parts and `@yyyy_mm`: the only formatters with a range to drop (#1088).
  f isa typeof(format_year_sql) && return format_year_sql(value; ranged = ranged)
  f isa typeof(format_month_sql) && return format_month_sql(value; ranged = ranged)
  f isa typeof(format_day_sql) && return format_day_sql(value; ranged = ranged)
  f isa typeof(format_hour_sql) && return format_hour_sql(value; ranged = ranged)
  f isa typeof(format_minute_sql) && return format_minute_sql(value; ranged = ranged)
  f isa typeof(format_second_sql) && return format_second_sql(value; ranged = ranged)
  f isa typeof(format_quarter_sql) && return format_quarter_sql(value; ranged = ranged)
  f isa typeof(format_quadrimester_sql) && return format_quadrimester_sql(value; ranged = ranged)
  f isa typeof(format_week_sql) && return format_week_sql(value; ranged = ranged)
  f isa typeof(format_week_day_sql) && return format_week_day_sql(value; ranged = ranged)
  f isa typeof(format_dow_sql) && return format_dow_sql(value; ranged = ranged)
  f isa typeof(format_doy_sql) && return format_doy_sql(value; ranged = ranged)
  f isa typeof(format_yyyy_mm) && return format_yyyy_mm(value; ranged = ranged)
  return _apply_formatter_other(f, value, ranged)
end

# The open arm (#1735): a callable no arm names, called as the filter path called it before. The value is
# taken unspecialized too (#1599 layer 3): `apply_formatter` is compiled once per value type, and each
# of those instances called its own copy of this arm, which a `juliac --trim` build then compiled per
# literal type the query builder's walk names (84 verifier rows on the read-only fixture). The call
# inside dispatches at run time either way, so one compiled copy serves every value.
@noinline _apply_formatter_other(@nospecialize(f), @nospecialize(value), ranged::Bool) =
  ranged ? f(value) : unranged_formatter(f)(value)

#═══════════════════════════════════════════════════════════════════════════════
# SECTION: Comparison Tools
#
# What is left here RESOLVES a foreign key's target; nothing here compares two models any more.
# `are_model_fields_equal` / `_compare_model_field` / `_compare_model_fields_prepare_fields` were
# `_alter_table_fields`' whole-model early-out, and #507 phase 2 retired them: the planner runs its
# per-column loop unconditionally and an empty `ColumnDelta` IS the "nothing changed" answer, so a
# second comparator can no longer disagree with the first. Do not reintroduce one — a difference the
# column IR cannot express is a missing fact in `ColumnSpec` (`src/column_ir.jl`), not an exception
# beside it.
#
# `_fk_targets_equal` — the "same parent?" rule these functions share with the IR — moved to
# `Kernel` with the IR itself (imported at the top of this file), because `ForeignKeyRef`'s equality
# is built on it and layer 1 is where a rule two modules share has to live.
#═══════════════════════════════════════════════════════════════════════════════

# The PHYSICAL table an FK points at, when the field can actually state one (#360): `to_table` on an
# introspected field, the resolved target's `model_table_name` on a declared one. `nothing` when it
# cannot — a still-String `.to`, which names a binding and cannot be turned back into a table.
#
# This exists because the live-vs-declared FK comparison used to recover the table from `.to` by
# LOWERCASING it, which only works while `.to` is exactly `uppercasefirst(<table>)`. That held only
# by accident: it is false for any table name `uppercasefirst` does not already make a legal
# identifier (`driver profile` binds as `Driver_profile`, which lowercases to `driver_profile` — a
# different table), and false for a mixed-case table (`Driver_Profile` lowercases to
# `driver_profile`) even before #360. Comparing the physical names directly removes the guesswork.
#
# `hasproperty`, not a type check: this is reached for any field carrying a `.to`, which includes
# `sManyToManyField` (no `to_table` slot — it falls through to the resolved-model branch). That path
# then behaves exactly as before, including the pre-existing `fk_target_column` `FieldError` an M2M
# pair raises. Nothing on the planner path can reach that: `column_spec` refuses a ManyToManyField
# outright, and `Migrations._spec_or_degraded` would report the column as changed rather than let a
# raise become "equal" (#69 fail-safe).
function _fk_reference_table(field::PormGField)::Union{String, Nothing}
  if hasproperty(field, :to_table)
    tbl = getproperty(field, :to_table)
    tbl isa AbstractString && !isempty(tbl) && return String(tbl)
  end
  to = field.to
  to isa PormGModel && return model_table_name(to)
  return nothing
end

# `_compare_field_foreign_key(new_field, old_field)` stood here until #522: the field-pair form of
# "same parent, same referenced column?". It delegated to `_fk_targets_equal` (Kernel) and had no
# `src/` caller left after #507 phase 2 — the planner compares two `ForeignKeyRef`s through
# `reference_delta`, and the readers no longer build a field for the live side at all. The #390
# decision it carried (compare the physical table EXACTLY, case included) is recorded on
# `_fk_targets_equal`, which is where the comparison is made.

"""
    _fk_target_binding(field) -> Union{String, Nothing}

The foreign key's target as a FOLDED JULIA BINDING — the fallback axis of `_fk_targets_equal`.

These are bindings, not physical tables: `_model_binding_name` applies `uppercasefirst`, so an
introspected `.to` is `Driver` where a models file may hold `driver`. Folding is what makes those the
same binding, and no engine's case rules are involved — which is why #390 removed the fold from the
physical-table axis and deliberately left it here.
"""
_fk_target_binding(field::PormGField)::Union{String, Nothing} =
  (to = field.to; to === nothing ? nothing :
                  format_model_name(string(to isa PormGModel ? to.name : to)))


#═══════════════════════════════════════════════════════════════════════════════
# SECTION: Fields
#═══════════════════════════════════════════════════════════════════════════════
# The field structs (`models/fields.jl`) are included at the top of this file since #1604, ahead of
# `ModelType`, whose `fields` holds the closed union of them (`AnyField`).

is_many_to_many_field(::PormGField)::Bool = false
is_many_to_many_field(::sManyToManyField)::Bool = true

# #27: type predicate for JSON/JSONB columns, mirroring is_many_to_many_field. Used by the
# querybuilder to (a) treat a non-terminal JSON field path as a value extraction (data__key)
# rather than a join hop, and (b) gate the JSON containment operators (@>, ?, ?|, ?&).
is_json_field(::PormGField)::Bool = false
is_json_field(::sJSONField)::Bool = true

function _model_reference_name(model_ref::Union{String, PormGModel})::String
  return model_ref isa PormGModel ? model_ref.name : String(model_ref)
end

function _same_model_reference(a::Union{String, PormGModel}, b::PormGModel)::Bool
  return format_model_name(_model_reference_name(a)) == format_model_name(b.name)
end

# A registered model's Julia binding, from its module's declared set (#1601, #1602): the binding
# whose value is this model. The many-to-many registration stores both sides' bindings on the relation.
# It replaced `_find_model_binding_name`, an identity scan over `names(_module)` (twice, the second
# with `usings = true`) whose last resort was a GUESS, `uppercasefirst(model.name)`; a model with no
# declared binding is now refused instead. The reverse-FK path reads its binding straight from
# `_collect_models_and_bindings`.
function _declared_binding(model::PormGModel)::String
  mod = model._module
  mod isa Module || throw(ModelDefinitionError(
    "The model \"$(model.name)\" is not registered, so it has no declared binding. Register the " *
    "models module that declares it (`Models.@models`)."))
  set = _model_set(mod)
  if set !== nothing
    for (b, m) in zip(set.bindings, set.models)
      m === model && return String(b)
    end
  end
  throw(ModelDefinitionError(
    "The model \"$(model.name)\" is registered with $(mod), but no binding in its `Models.@models` " *
    "line holds it."))
end

_schema_model(models::Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}, model_ref::PormGModel)::PormGModel = model_ref

function _schema_model(models::Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}, model_ref::String)::PormGModel
  target_name = format_model_name(model_ref)
  for (binding_name, info) in models
    model = info[:model]
    if format_model_name(String(binding_name)) == target_name || format_model_name(model.name) == target_name
      return model
    end
  end
  throw(ModelDefinitionError("The model $(model_ref) referenced by a ManyToManyField is not defined"))
end

function _many_to_many_table_name(source_model::PormGModel, field_name::String, field::sManyToManyField, settings::PormGSettings)::String
  field.db_table !== nothing && return field.db_table
  source_name = get_model_name(source_model, settings, false)
  return format_model_name("$(source_name)_$(field_name)")
end

# `prefix` exists for the SELF-REFERENTIAL case (#364) and is empty everywhere else. It prefixes the
# whole derived name rather than being spliced in, so `from_`/`to_` land where Django puts them and
# the stem stays byte-identical to the ordinary derivation.
function _many_to_many_column_name(model::PormGModel, pk_field::String; prefix::String = "")::String
  return format_fild_name("$(prefix)$(format_model_name(model.name))_$(pk_field)")
end

# Could this through-model field serve as the join key for the end that points at `target_model`
# (#377)? Used by the PIN path only — `_infer_through_field` below deliberately asks a STRICTER
# question, and the difference between the two is the point of having both.
#
# LENIENT on an unresolved reference, and that is load-bearing rather than sloppy. A `String` `.to`
# holds the target's Julia BINDING, not its table or logical name (#360/#386), and recovering a model
# from it by case-fold is only the correct inverse while the binding happens to be
# `uppercasefirst(model.name)` — the exact flaw #388 closed elsewhere. `Driver = Model("drivers", ...)`
# breaks it, and that is this repo's own house idiom. Worse, whether a through model's foreign keys
# are still strings HERE depends on where its binding sorts in the single registration loop of
# `set_models`, so a strict test would accept or refuse the same models file across a rename.
#
# Refusing would also point fail-closed in the wrong direction: `_infer_through_field` ALREADY fails
# on that shape, and pinning is the documented rescue for exactly that (`docs/src/many_to_many.md`).
# So verify what can be verified and take the human's word otherwise. The E338 half still fires, and
# it is the half that catches the common slip — a `db_column` written where a field name belongs.
#
# `to` is read once (#1690): the field is mutable, so a second `f.to` after the `isa` test is not
# narrowed, and the call took the slot's whole union, whose abstract `PormGModel` member made it a
# dynamic call (a `juliac --trim` verifier row). `ModelType` is the only concrete `PormGModel`.
function _through_fk_for(f, target_model::PormGModel)::Bool
  f isa sRelationalColumn || return false
  to = f.to
  return !(to isa ModelType) || _same_model_reference(to, target_model)
end

# Is `pin` a usable `source_field` / `target_field` for the end that points at `target_model` (#377)?
#
# Two conditions, and they are the two Django checks for `through_fields`: the pin must name a FIELD
# on the through model (`fields.E338`), and that field must be a foreign key TO the model this end
# stands for (`fields.E339`). Checking only the first is not enough — the two ends of a through model
# are usually both foreign keys, so a pin that names the wrong one passes a mere existence test and
# builds a relation whose join keys are swapped: SQL that executes and returns the wrong rows.
_is_through_pin_for(through_model::PormGModel, pin::String, target_model::PormGModel)::Bool =
  haskey(through_model.fields, pin) && _through_fk_for(through_model.fields[pin], target_model)

# Composes the refusal for a pin `_is_through_pin_for` rejected; the CALL SITE throws it, per the
# query-builder funnel convention (helpers compose the message, call sites throw). It separates the two rejection
# reasons because the remedies differ — a name that is not a field at all is usually a `db_column`
# written where a field name belongs, while a name that IS a field but points elsewhere is usually
# the two ends written the wrong way round. Lists the foreign keys that would have worked, because
# the pin exists precisely for the case where a human has to choose between several.
#
# The two models are KEYWORDS on purpose: `target_model` and `owner_model` are the same object on the
# source arm, so transposing two adjacent positionals would compile, run, and quietly name the wrong
# model on the target arm — with the suggestion list to match, and no test able to see it.
function _through_pin_invalid(through_model::PormGModel, pin::String, field_name::String, option::String;
                              target_model::PormGModel, owner_model::PormGModel)::ModelDefinitionError
  # The SAME predicate that rejected the pin, so the suggestion can never contradict the refusal —
  # in particular it cannot claim "no foreign key at all" about a key the check would have accepted.
  usable = sort!([String(n) for (n, f) in through_model.fields if _through_fk_for(f, target_model)])
  reason = if !haskey(through_model.fields, pin)
    "is not a field of the through model $(through_model.name). Pin the FIELD name, not the " *
    "db_column — the column is resolved from the field"
  else
    "is a field of the through model $(through_model.name) but not a foreign key to " *
    "$(target_model.name), which is the side $(option) names"
  end
  usable_msg = isempty(usable) ?
    "That through model has no foreign key to $(target_model.name) at all" :
    "Foreign keys to $(target_model.name): $(join(usable, ", "))"
  return ModelDefinitionError(
    "ManyToManyField $(owner_model.name).$(field_name) pins $(option) = \e[31m$(pin)\e[0m, which " *
    "$(reason). $(usable_msg).")
end

# NOTE the deliberate asymmetry with `_through_fk_for` above: inference uses the STRICT comparison,
# and must. It is choosing among candidates, so counting an unresolved reference as a match would make
# every foreign key on the through model a candidate and then either pick the wrong one or report a
# spurious ambiguity. A pin has no such problem — the human already chose — which is why the pin
# path is allowed to be lenient, and is the documented rescue when this function cannot decide (#377).
function _infer_through_field(through_model::PormGModel, target_model::PormGModel, role::String)::String
  matches = String[]
  for (field_name, field) in through_model.fields
    field isa sRelationalColumn || continue
    # A resolved target or a binding name. The assertion narrows the slot's type, whose abstract
    # `PormGModel` member made the call dynamic (#1690). A foreign key always has a target, so it
    # cannot fail.
    if _same_model_reference(field.to::Union{String, ModelType}, target_model)
      push!(matches, field_name)
    end
  end

  length(matches) == 1 && return matches[1]
  isempty(matches) && throw(ModelDefinitionError("The explicit through model $(through_model.name) has no foreign key to $(target_model.name) for the many-to-many $(role) side"))
  throw(ModelDefinitionError("The explicit through model $(through_model.name) has multiple foreign keys to $(target_model.name); set $(role)_field explicitly"))
end

function _relation_from_many_to_many(
  owner_model::PormGModel,
  owner_binding::String,
  field_name::String,
  field::sManyToManyField,
  related_model::PormGModel,
  related_binding::String,
  settings::PormGSettings;
  _module::Union{Module, Nothing}=nothing,
  model_map::Union{Nothing, Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}}=nothing,
  reverse_accessor::Union{Nothing, String}=nothing,
)
  owner_pk_sym = get_model_pk_field(owner_model)
  related_pk_sym = get_model_pk_field(related_model)
  owner_pk_sym === nothing && throw(ModelDefinitionError("ManyToManyField $(owner_model.name).$(field_name) requires the source model to define a single primary key"))
  related_pk_sym === nothing && throw(ModelDefinitionError("ManyToManyField $(owner_model.name).$(field_name) requires the target model to define a single primary key"))

  owner_pk = String(owner_pk_sym)
  related_pk = String(related_pk_sym)
  # The auto path already yields a PHYSICAL table: `_many_to_many_table_name` returns `field.db_table`
  # verbatim when the field pins one, and the synthesized name otherwise (#59/#345).
  through_table_name = _many_to_many_table_name(owner_model, field_name, field, settings)
  through_resolved = nothing
  # #364: a SELF-referential relation derives the same string for both ends, because both ends are
  # the same model. That is not a cosmetic clash — `synthesize_many_to_many_through_models` builds
  # the through model from a `Dict{Symbol, Any}` keyed on these two names, so the duplicate key
  # resolves last-wins and the join table is created with ONE endpoint column instead of two.
  # Silently: no error, and a table that cannot represent the relation it exists for.
  #
  # Django's rule for this case differs from its normal one for exactly that reason — one table
  # cannot carry the same column twice — so it names the ends `from_<model>_id` / `to_<model>_id`.
  # PormG keeps its own `<model>_<pk>` stem rather than Django's hardcoded `_id`, so a model keyed on
  # `ref_code` gets `from_driver_ref_code`; for the usual `id` pk the two spellings coincide.
  #
  # Gated on NEITHER side being pinned, not per-side. `ManyToManyField("Driver", source_field =
  # "mentor_id")` on a self-relation already yields the valid pair `mentor_id` / `driver_id` today —
  # deriving `to_driver_id` for the unpinned half would rewrite a working schema. Explicit wins here
  # as it does everywhere else; the residue (a pin that collides with the derived half) is caught by
  # the guard below rather than by silently overriding what the user wrote.
  #
  # #1207: derived on the AUTO path only. The `through` branch below takes all four names from the
  # through model, so a `<model>_<pk>` derived for it was dead work that could only fail: on a model
  # named `Driver_` the derivation is `driver__id`, which `format_fild_name` refuses.
  #
  # #1690: the two pins and `through` are read ONCE. `sManyToManyField` is mutable, so a second read
  # of a slot is not narrowed by the test on the first: `field.source_field === nothing ? … :
  # field.source_field` stays `Union{Nothing, String}`, and a re-read `field.through` keeps the
  # abstract `PormGModel`, which is what made the calls below dynamic (`juliac --trim` verifier
  # rows, #1599). A local is narrowed by the test.
  source_pin = field.source_field
  target_pin = field.target_field
  through_ref = field.through
  if through_ref === nothing
    self_relation = _same_model_reference(owner_model, related_model)
    if self_relation && source_pin === nothing && target_pin === nothing
      owner_column = _many_to_many_column_name(owner_model, owner_pk; prefix = "from_")
      related_column = _many_to_many_column_name(related_model, related_pk; prefix = "to_")
    else
      owner_column = source_pin === nothing ? _many_to_many_column_name(owner_model, owner_pk) : source_pin
      related_column = target_pin === nothing ? _many_to_many_column_name(related_model, related_pk) : target_pin
    end
    # #377: on the AUTO path the field name and the physical column are the same string by
    # construction — `synthesize_many_to_many_through_models` builds the join table FROM these very
    # names, so there is no user-declared `db_column` anywhere to diverge from.
    owner_field = owner_column
    related_field = related_column
  else
    # `ModelType` at every arm (#1690): registration resolves `through` to the model itself (#1601),
    # `ModelType` is the only concrete `PormGModel`, and the planner's schema map holds models. Typed
    # `PormGModel` (or the slot's whole union), every call below on it dispatched at run time. What is
    # not a model is a binding or table name, a `String`; testing for it is what narrows the argument
    # the two resolvers take, since `isa ModelType` cannot take an abstract type out of the slot's union.
    through_model::ModelType = if through_ref isa ModelType
      through_ref
    elseif through_ref isa String && _module !== nothing
      _declared_target(_module, through_ref, owner_model, field_name, "ManyToManyField's through")
    elseif through_ref isa String && model_map !== nothing
      _schema_model(model_map, through_ref)::ModelType
    else
      throw(ModelDefinitionError("Cannot resolve explicit through model $(_target_label(through_ref)) for $(owner_model.name).$(field_name)"))
    end

    # The through model's PHYSICAL table (#363), not its logical `.name`. Same rule — and the same
    # reason — as the related side in `_insert_many_to_many_joins`: the logical name is what
    # IDENTIFIES the model, but this slot is rendered as a table. Reading `.name` here is what made
    # every join and every mutator address `membership` where the real table is `racing_membership`.
    # The model itself is recorded below, so nothing has to recover it from this string.
    through_table_name = model_table_name(through_model)
    through_resolved = through_model
    # FIELD names, both arms (#377). That is what `_infer_through_field` returns, and what
    # `source_field` / `target_field` are documented to take — the same contract as Django's
    # `through_fields`, which `_get_m2m_attr` matches against the through FK's `name`.
    owner_field = source_pin === nothing ? _infer_through_field(through_model, owner_model, "source") : source_pin
    related_field = target_pin === nothing ? _infer_through_field(through_model, related_model, "target") : target_pin
    # A bad pin used to die in the `getindex` below with a bare `KeyError` — or, when it named a
    # non-FK field, one line further on with a `FieldError` about `.pk_field` — naming neither model
    # nor field, and in neither case a `PormGError`. A pin naming the WRONG foreign key did not fail
    # at all: it built a relation with the join keys swapped. Pinning the COLUMN name is also now the
    # likeliest slip, because it was the documented workaround for #377 before this commit removed
    # the need for it. Django refuses all three as system checks (`fields.E338`/`E339`); this is that
    # rule, raised where models are defined.
    #
    # Inferred names cannot reach it — `_infer_through_field` returns a key it just read off
    # `through_model.fields` after testing the very same predicate — so it fires only on a pin.
    _is_through_pin_for(through_model, owner_field, owner_model) || throw(_through_pin_invalid(
      through_model, owner_field, field_name, "source_field";
      target_model = owner_model, owner_model = owner_model))
    _is_through_pin_for(through_model, related_field, related_model) || throw(_through_pin_invalid(
      through_model, related_field, field_name, "target_field";
      target_model = related_model, owner_model = owner_model))
    # A foreign key or a one-to-one: `_is_through_pin_for` has just tested exactly that
    # (`_through_fk_for`), so the assertion cannot fail. It reads `.pk_field` on two types rather
    # than across the field set's 29 members, 27 of them throwing arms (#1690).
    owner_fk = through_model.fields[owner_field]::sRelationalColumn
    related_fk = through_model.fields[related_field]::sRelationalColumn
    owner_pk = owner_fk.pk_field === nothing ? owner_pk : _own_spelling(owner_model, String(owner_fk.pk_field))   # #2081: the link model may be wired later
    related_pk = related_fk.pk_field === nothing ? related_pk : _own_spelling(related_model, String(related_fk.pk_field))
    # #377: the through side's PHYSICAL columns, resolved ONCE — the column-axis mirror of the
    # `model_table_name` call above. The eight sites that render these (both through-side join keys
    # in `_insert_many_to_many_joins`, the four manager mutators, and the `_m2m_current_ids`
    # read-back) all want the column and none of them can see the through model, so resolving here
    # is what keeps them correct without teaching each one to re-resolve. `model_column` is a strict
    # no-op when the field declares no `db_column`, which is why the common case is untouched.
    owner_column = model_column(through_model, owner_field)
    related_column = model_column(through_model, related_field)
  end

  # #364, fail-closed. Everything downstream — the synthesized through model's field `Dict`, the
  # unique index, both join legs, the manager mutators — assumes these two name DIFFERENT columns.
  # The derivation above can no longer produce a pair that violates it, so what is left is what a
  # user wrote: both sides pinned to one name, or one side pinned to the string the other derives.
  # Placed after the `through` block so it covers the explicit path too, where `source_field` /
  # `target_field` bypass `_infer_through_field` entirely.
  #
  # #377 widened what this catches without moving it: on the explicit path these are now the RESOLVED
  # columns, so two DISTINCT through fields that both pin the same `db_column` are refused here as
  # well. That is the condition the message always described — one join table cannot carry the same
  # column twice — and it was previously invisible, because the comparison saw field names.
  # The remedy depends on WHICH way the pair collided (#377). Two different fields landing on one
  # column is a `db_column` clash and no amount of re-pinning fixes it — saying "set them to distinct
  # names" there sends the reader to the one thing that is already true.
  owner_column == related_column && throw(ModelDefinitionError(
    "ManyToManyField $(owner_model.name).$(field_name) resolves both join columns to \e[31m$(owner_column)\e[0m; " *
    "one join table cannot carry the same column twice. " *
    (owner_field == related_field ?
      "Set source_field and target_field to distinct names." :
      "The fields $(owner_field) and $(related_field) both map to that column — give one of them a distinct db_column.")))

  # #396: `set_models` computes this from the per-target relation group and threads it in, so the
  # slot the many-to-many manager filters on (`_m2m_query` reads `relation.inverse_accessor`) is the
  # SAME string that lands in the target's `related_objects`. Re-deriving it here instead would let
  # the two disagree, and every `.all()` on the manager would traverse the join table backwards and
  # silently answer the opposite question.
  #
  # The fallback is the lone-relation derivation — the only shape the callers that cannot see a group
  # (`add_field!`, `synthesize_many_to_many_through_models`) can produce.
  inverse_accessor = reverse_accessor !== nothing ? reverse_accessor :
    (field.related_name === nothing ? get_model_name(owner_model, settings, false) : field.related_name)
  return ManyToManyRelation(
    field_name=field_name,
    through_table=through_table_name,
    owner_model=owner_model.name,
    owner_binding=owner_binding,
    owner_pk=owner_pk,
    owner_column=owner_column,
    owner_field=owner_field,
    related_model=related_model.name,
    related_binding=related_binding,
    related_pk=related_pk,
    related_column=related_column,
    related_field=related_field,
    inverse_accessor=inverse_accessor,
    reverse=false,
    # #65: persist the already-resolved model objects (both sides arrive here resolved from either
    # load lifecycle) so the relation is a fully-resolved reference, not just strings.
    owner_model_resolved=owner_model,
    related_model_resolved=related_model,
    # `nothing` on the auto path — see the slot's comment on `ManyToManyRelation` (#363).
    through_model_resolved=through_resolved,
  )
end

function _reverse_many_to_many_relation(relation::ManyToManyRelation, reverse_accessor::String)::ManyToManyRelation
  return ManyToManyRelation(
    field_name=reverse_accessor,
    through_table=relation.through_table,
    owner_model=relation.related_model,
    owner_binding=relation.related_binding,
    owner_pk=relation.related_pk,
    owner_column=relation.related_column,
    # Swapped with its column (#377), not carried: `*_field` names ONE SIDE's foreign key on the
    # through model, so it follows that side across the flip exactly as `*_column` does. Contrast
    # `through_model_resolved` below, which is deliberately not swapped because the join table is
    # not a side.
    owner_field=relation.related_field,
    related_model=relation.owner_model,
    related_binding=relation.owner_binding,
    related_pk=relation.owner_pk,
    related_column=relation.owner_column,
    related_field=relation.owner_field,
    inverse_accessor=relation.field_name,
    reverse=true,
    # #65: swap the resolved sides to match the swapped string fields above.
    owner_model_resolved=relation.related_model_resolved,
    related_model_resolved=relation.owner_model_resolved,
    # NOT swapped (#363): there is one join table and it sits between the two sides, so it is the
    # same model read from either direction — unlike every slot above, which names one side.
    through_model_resolved=relation.through_model_resolved,
  )
end

function _cache_many_to_many_relation!(model::PormGModel, accessor::String, relation::ManyToManyRelation)
  model.cache.many_to_many[accessor] = relation
  return relation
end

function _register_many_to_many_relation!(_module::Module, settings::PormGSettings, model::PormGModel,
    field_name::String, field::sManyToManyField;
    related_model::Union{Nothing, PormGModel}=nothing,
    reverse_accessor::Union{Nothing, String}=nothing)::Nothing
  # #396: `set_models` has already resolved the target and derived the accessor from the model's
  # per-target relation group, and passes both in. The fallbacks serve `add_field!` and any caller
  # that holds one field rather than a whole model.
  related_model === nothing &&
    (related_model = _declared_target(_module, field.to, model, field_name, "ManyToManyField"))
  relation = _relation_from_many_to_many(
    model,
    _declared_binding(model),
    field_name,
    field,
    related_model,
    _declared_binding(related_model),
    settings,
    _module=_module,
    reverse_accessor=reverse_accessor,
  )
  _cache_many_to_many_relation!(model, field_name, relation)

  accessor = relation.inverse_accessor
  derived = field.related_name === nothing
  # #364, widened by #396: the accessor is checked against the TARGET's field names ALWAYS, not only
  # on a self-relation. `_build_row_join` resolves a field before a reverse accessor at every hop, so
  # a name that is also a field on the model the accessor lands on registers cleanly and is then
  # permanently unreachable — surfacing later as a raw internal error rather than a definition one.
  #
  # The self case is this same rule with `related_model === model`, and it was the only one #364
  # could reach: a self-relation puts both accessors on ONE model but in two DIFFERENT dicts — the
  # forward one in `model.cache.many_to_many` (written just above), the reverse one in
  # `related_objects` — and the readers consult the cache FIRST
  # (`has_many_to_many_accessor` / `get_many_to_many_relation`). That is not a merely dead accessor:
  # the manager's `_m2m_query` filters on `inverse_accessor`, so every `.all()` would traverse the
  # join table backwards and silently answer the opposite question.
  # #420. The separator check is repeated HERE, at the write, and not left to `_reverse_accessor_for`.
  # `accessor` can also arrive from `_relation_from_many_to_many`'s own fallback derivation, which
  # does not pass through that funnel. No `src/` call site reaches the fallback today — both pass
  # `reverse_accessor` explicitly — but `test/unit/test_many_to_many.jl` calls this registrar
  # directly with none, so "every accessor is checked" is only true if the check sits where the
  # accessor is STORED rather than only where one of its two producers computes it.
  #
  # Only an explicit `through=` model reaches this for a DERIVED name: the auto path derives the
  # join column `<model>_id`, which `format_fild_name` already refuses for a model name ending in
  # `_` or containing `__`, so the guard is shadowed there.
  _illegal_accessor_name(accessor) &&
    throw(_reverse_accessor_unaddressable(model, field_name, related_model, accessor, derived,
                                          get_model_name(model, settings, false)))
  haskey(related_model.fields, accessor) &&
    throw(_reverse_accessor_shadows_field(model, field_name, related_model, accessor, derived))
  haskey(related_model.related_objects, accessor) &&
    throw(_reverse_accessor_taken(model, field_name, related_model, accessor, derived,
                                  _accessor_holder(related_model.related_objects[accessor])))
  related_model.related_objects[accessor] = _reverse_many_to_many_relation(relation, accessor)
  # #396: NO write-back to `field.related_name`. It used to be the idempotency latch — a second
  # `set_models` run saw an explicit name and took a different branch to the same key — but the
  # derivation is a pure function of the model name, the field name and the group size now, so the
  # latch is dead weight. Removing it keeps `related_name === nothing` meaning "the declaration named
  # none", which is what stops `Model_to_str` baking a PormG-invented accessor into a regenerated
  # source file.
  return nothing
end

function has_many_to_many_accessor(model::PormGModel, accessor::String)::Bool
  if haskey(model.cache.many_to_many, accessor)
    return true
  end
  return haskey(model.related_objects, accessor) && model.related_objects[accessor] isa ManyToManyRelation
end

function get_many_to_many_relation(model::PormGModel, accessor::String)::ManyToManyRelation
  if haskey(model.cache.many_to_many, accessor)
    return model.cache.many_to_many[accessor]
  elseif haskey(model.related_objects, accessor) && model.related_objects[accessor] isa ManyToManyRelation
    return model.related_objects[accessor]::ManyToManyRelation
  end
  throw(ModelDefinitionError("The accessor $(accessor) is not a ManyToMany relation on model $(model.name)"))
end

function strip_many_to_many_fields(model::PormGModel)::PormGModel
  # Ordered, and load-bearing (#544): every model reaching the migration planner passes through
  # here, so a plain `Dict` would re-hash the column order back to arbitrary at the last step before
  # DDL is rendered — undoing the fix for exactly the path it exists to fix.
  physical_fields = OrderedCollections.OrderedDict{String, AnyField}()
  for (field_name, field) in model.fields
    is_many_to_many_field(field) && continue
    physical_fields[field_name] = field
  end

  physical_field_names = [field_name for field_name in model.field_names if haskey(physical_fields, field_name)]
  return ModelType(
    name=model.name,
    # MUST be carried (#59). This rebuilds a ModelType field by field, so an omitted slot silently
    # @kwdef-defaults — and every model reaching the migration planner passes through here
    # (`synthesize_many_to_many_through_models`). Dropping `db_table` left the plan keyed by the
    # physical name while the model it renders from had reverted to the logical one, so
    # `CREATE TABLE` and the FK `REFERENCES` disagreed — the exact split this option closes — and a
    # second `makemigrations` proposed dropping the live table.
    #
    # Gated on `model_has_db_table` rather than reading `model.db_table`: the signature accepts any
    # `PormGModel`, and a bare `model_table_name` would wrongly PIN the logical name onto every model
    # that declares no override.
    db_table=(model_has_db_table(model) ? model_table_name(model) : nothing),
    # Carried for the same reason as `db_table` (#741): an omitted slot @kwdef-defaults to `true`, so
    # every unmanaged model would reach the planner managed again and have its view planned as a
    # `CREATE TABLE` — or the table another system owns altered and rebuilt.
    managed=model_is_managed(model),
    fields=physical_fields,
    field_names=physical_field_names,
    related_objects=copy(model.related_objects),
    _module=model._module,
    connect_key=model.connect_key,
    cache=copy(model.cache),
  )
end

function synthesize_many_to_many_through_models(current_schema::Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}, settings::PormGSettings)
  expanded = Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}()

  for (model_name, model_info) in current_schema
    expanded[model_name] = Dict{Symbol, Union{Bool, PormGModel}}(
      :model => strip_many_to_many_fields(model_info[:model]),
      :exist => model_info[:exist],
    )
  end

  for (model_name, model_info) in current_schema
    source_model = model_info[:model]
    # No binding on this lifecycle, and none is guessed (#1601): the relation is a transient carrier
    # for the through-table SHAPE only — the five slots consumed below are `through_table`,
    # `owner_column`, `related_column`, `owner_pk`, `related_pk` — and it is discarded rather than
    # stored on a model. `_load_current_models` (planner.jl) never runs `set_models`, so the models
    # carry no registration to read a binding from; the two binding slots stay empty.
    owner_binding = ""
    for (field_name, field) in source_model.fields
      is_many_to_many_field(field) || continue
      field.through === nothing || continue

      target_model = _schema_model(current_schema, field.to)
      related_binding = ""
      relation = _relation_from_many_to_many(source_model, owner_binding, field_name, field, target_model, related_binding, settings, model_map=current_schema)
      # A key into an UNMANAGED end carries no database constraint (#741): that end may be a view, which
      # cannot be referenced, and the planner refuses a constrained key into an unmanaged model — so
      # without this a join table between a managed and an unmanaged model could never be planned.
      through_fields = Dict{Symbol, Any}(
        :id => IDField(),
        Symbol(relation.owner_column) => ForeignKey(source_model, pk_field=relation.owner_pk, on_delete=CASCADE,
                                                    db_constraint=model_is_managed(source_model)),
        Symbol(relation.related_column) => ForeignKey(target_model, pk_field=relation.related_pk, on_delete=CASCADE,
                                                      db_constraint=model_is_managed(target_model)),
      )
      # `through_table` is the physical name on both branches of `_relation_from_many_to_many`, but
      # this loop only ever reaches the AUTO one (`field.through === nothing || continue` above), so
      # the synthesized model's own name IS its table and the planner's physical keying holds (#363).
      through_model = Model(relation.through_table, through_fields)
      # Django's rule (#741): the auto join table is unmanaged only when BOTH ends are. A managed end
      # still owns its half of the relation, so the table it needs is created.
      through_model.managed = model_is_managed(source_model) || model_is_managed(target_model)
      # `field` is the declaring field's name, which the table name ends in (`<model>_<field>`): the
      # planner's rename-follow uses it to tell the same relation from another one (#911).
      through_model.cache.many_to_many_auto = AutoJoinTable(
        field_name, relation.owner_column, relation.related_column,
        "$(relation.through_table)_$(relation.owner_column)_$(relation.related_column)_uniq")
      through_key = Symbol(relation.through_table)
      if haskey(expanded, through_key)
        existing = expanded[through_key][:model]
        existing_auto = existing.cache.many_to_many_auto
        if existing_auto === nothing ||
           existing_auto.owner_column != relation.owner_column ||
           existing_auto.related_column != relation.related_column
          throw(ModelDefinitionError(
            "Auto-generated through table $(relation.through_table) for $(source_model.name).$(field_name) " *
            "collides with an existing model or another ManyToManyField. " *
            "Define an explicit `through=` model or override `db_table=` to disambiguate."))
        end
      end
      expanded[through_key] = Dict{Symbol, Union{Bool, PormGModel}}(:model => through_model, :exist => false)
    end
  end

  return expanded
end

#═══════════════════════════════════════════════════════════════════════════════
# SECTION: Auxiliar Functions
#═══════════════════════════════════════════════════════════════════════════════

"""
    format_string(x)

Format the input `x` as a Julia source literal if it is an `AbstractString`, otherwise return `x`
as is.

`AbstractString`, not `String` (#602): the `else` branch returns its argument RAW, so a `SubString`
(or any other non-`String` string) used to be written into the generated file unquoted and
unescaped — exactly the source-that-does-not-parse the `escape_string` below exists to prevent, and
silently rather than with an error.

Used to render generated model files (`Model_to_str`). The value is `escape_string`d because the
strings reaching it are no longer all pre-validated identifiers: since #317 an arbitrary live column
name can arrive here as a `db_column = "…"` value, and `db_table = "…"` (#59) has always been able to.
A column named `say "hi"` would otherwise emit source that does not parse.

The `esc` argument REPLACES `escape_string`'s default rather than adding to it, so it must list `"`
as well as `\$`. Both are needed: an unescaped `"` closes the literal early, and an unescaped `\$`
emits source that parses but silently *interpolates* — `cost\$usd` would become the value of `usd`
rather than the column name. (A backslash is escaped unconditionally, `esc` or not.)

**One value type deliberately takes the raw `else` branch and is still correct: a `NamedTuple`**, the
pinned form of #496's `db_default`. Interpolating one emits `(postgres = "now()", sqlite = nothing)`,
which is valid Julia that parses back to an equal value, because Julia's own `show` for a
`NamedTuple` renders its `String` fields as escaped literals — verified for `'`, `"`, `\$`, `\\` and
`\$\$`-quoted bodies. A `format_string(::NamedTuple)` method was considered and rejected: it would be
a second escaper competing with the one above, and the round trip is pinned by a test
(`test_db_default.jl`) rather than by hand-rolled escaping. What must NOT take this branch is a
`Symbol` — it would emit a bare identifier — which is exactly why `db_default` pins its engine with a
`NamedTuple` rather than a `Symbol` slot.
"""
function format_string(x)
  if x isa AbstractString
    return "\"$(escape_string(x, "\$\""))\""
  else
    return x
  end
end

# ── Numeric `default=` / width coercion (#598 → #614) ──────────────────────────────────────────
# The converters `validate_default` hands the nine numeric constructors (`IDField`, `ForeignKey`,
# `OneToOneField`, the four integer fields, `FloatField`, `DecimalField`). The integer WIDTH keywords
# (`max_length`, `max_digits`, `decimal_places`) do not come here — they go through `_int_kwarg` in
# `src/models/fields.jl` (#614, #646).
#
# #614: `format2int64` had NO `Integer` method — only `AbstractString` and `Decimals.Decimal`. A
# plain `Int64` never reached it (it satisfies `validate_default`'s `default isa expected_type` fast
# path and returns early), so every OTHER integral spelling missed both methods, raised a
# `MethodError`, and `validate_default`'s bare `catch` relabelled it as
# "Expected type: Union{Nothing, Int64}, got: Int32" — blaming the value's TYPE for a missing
# CONVERSION, the same shape as the dead `parse(String, x)` #612 removed from the text family.
# `format2float64` spelled it differently and broke identically: `Union{Int, AbstractString}` names
# the concrete `Int64` where `Real` is meant. Net effect: `CharField(default = Int32(5))` stored
# "5" while `IntegerField(default = Int32(5))` was refused — a width fine in a TEXT column rejected
# by an INTEGER one.
#
# The policy below is not invented here. `Migrations._coerce_default`
# (`src/migrations/introspection.jl`) has always done exactly this — `Bool` refused, `Integer` to
# `Int64`, `Real` to `Float64`, `AbstractString` through these converters — and its docstring says
# it applies "the coercion each field constructor's `validate_default` converter applies". It did
# not; the two sides of that seam disagreed, which is the drift that helper exists to prevent.
# `_fk_default_or_warn` in the same file open-codes the `Integer` arm for the same reason.
#
# `Bool` is excluded deliberately, matching `_default_string`s carve-out (`src/models/fields.jl`)
# and `_coerce_default`s two `value isa Bool && throw` lines. `Bool <: Integer <: Real`, so a
# naive widening would silently store `true` as `1`; it is refused on these fields today and stays
# refused. (`_fk_default_or_warn` is cited above only for its `Integer` arm — it deliberately does
# NOT refuse a `Bool`, because a SQLite 0/1 boolean default is what the column really stores.)
#
# #632 closed the last arm of the seam, and it closed it by NARROWING the declared side:
# `format2int64(::Decimals.Decimal)` is gone. Before, `IntegerField(default = Decimal(0,5,0))`
# stored 5 while `_coerce_default(Decimal(0,5,0), CInt64())` refused it as "not a valid default for
# this column type" — so `LiteralDefault`'s `isequal` was not the real comparison `_coerce_default`
# exists to guarantee (#522). Three reasons the DECLARED side is the one that moved:
#
#   - `_coerce_default` is the stated owner of this policy ("the coercion each field constructor's
#     `validate_default` converter applies"), and its integer branch is Bool refused / Integer to
#     Int64 / AbstractString parsed, with no Decimal arm and a catch-all refusal. Moving the live
#     side would have meant rewriting the rule to match an accident.
#   - `docs/src/read/filters_and_aggregates.md` already documented the integer `default=` contract
#     WITHOUT `Decimal`. The narrowing makes the code match a page that was already right.
#   - The acceptance was spelling-dependent, not value-dependent, which is the part that makes it
#     an accident rather than a feature. `Int64(::Decimal)` only works at scale 0, and nothing
#     normalizes a Decimal on the way in:
#         Decimal(0,  5,  0) =  5    -> 5
#         Decimal(0,  5, -1) =  0.5  -> ArgumentError   (right answer, wrong reason)
#         Decimal(0, 50, -1) =  5.0  -> ArgumentError   (integral, and still refused)
#     `parse(Decimal, "5.0")` happens to normalize to scale 0 and so DID work, which is why the
#     gap read as harmless: whether a value was accepted depended on how the Decimal was built,
#     not on what it denoted. Widening the live side would have copied that onto both sides.
#
# This is `default=` only. The VALUE path is unchanged and still takes an integer-valued Decimal on
# an integer column — `validate_field_data`'s integer arm (`querybuilder/value_validation.jl`) has
# always had its own `Int64(value)` try and never routed through here, so the Django-parity rule it
# implements is untouched. The split is deliberate and pinned in
# `test_field_validation_and_operations.jl`: a Decimal is a valid integer VALUE, not a valid
# integer DEFAULT, because only the default has to agree with what introspection reads back.
#
# `format2float64(::Real)` is deliberately UNTOUCHED: `Decimal <: Real`, so `FloatField` takes one (and
# `DecimalField` did, until #1955 gave it `format2decimal`), and `_coerce_default`'s `CFloat64` arm always did. The
# two families differ because the columns differ — a float column can hold a scaled value and an
# integer column cannot — so this is the asymmetry being correct, not a second gap.
#
# Since #1968 a constructor shows these throws: `validate_default` keeps a converter's `PormGError` text behind
# "Invalid default value for <Field>: ". What it still relabels with its generic "Expected type: …" text is a
# non-PormG exception — an out-of-range `IntegerField(default = big(2)^70)` raises `InexactError` in
# `format2int64(::Integer)` below and still reports a type mismatch rather than a magnitude one. The
# `Migrations` callers above invoke these directly and see the message as it is.
#
# #780: the two `AbstractString` arms are base 10, on #773's grammar. Julia's `parse` reads `0x`/`0b`/
# `0o` prefixes and hex floats (`"0x1p4"`), a space after the sign (`"+ 1"`) and, for floats,
# `"Inf"`/`"NaN"`, so `IntegerField(default = "0x10")` stored 16 while the same string was refused as
# a VALUE (`format_number_sql`, `value_validation.jl`). A declaration now takes exactly the spellings a
# value does. The float arm is also where the `isfinite` check in the `Real` arm below was missing:
# `FloatField(default = Inf)` was refused and `FloatField(default = "Inf")` stored `Inf`.
# `_base10_or_refuse` names the prefix, matching #773's refusal text — for the callers that see it,
# the migration readers, and since #1968 the constructor too, behind the field's name.
function _base10_or_refuse(x::AbstractString, what::AbstractString)::String
  s = String(strip(x))
  has_non_decimal_prefix(s) &&
    throw(FieldValidationError("the value '$x' uses a non-decimal prefix (0x, 0b or 0o). Write the number in base 10."))
  is_base10_number(s) || throw(FieldValidationError("the value '$x' is not a base-10 $what"))
  return s
end
function format2int64(x::AbstractString)::Int64
  v = tryparse(Int64, _base10_or_refuse(x, "integer"); base = 10)
  # `nothing` here is a well-formed number that is not an integer (`"12.5"`, `"1e3"`) or one wider
  # than `Int64`; both were an `ArgumentError`/`OverflowError` from `parse` before, now in the taxonomy.
  v === nothing && throw(FieldValidationError("the value '$x' is not an integer that fits in Int64"))
  return v
end
# (#632) There is no `format2int64(::Decimals.Decimal)`. Its absence is the fix, so it is named
# here rather than left as a silence: a `Decimal` now misses both methods, raises a `MethodError`,
# and `validate_default`'s `catch` relabels it into the taxonomy as a `FieldValidationError` — the
# same refusal `_coerce_default` gives. See the seam paragraph above for why the declared side is
# the one that moved.
function format2int64(x::Integer)::Int64
  # #614. `Int64(x)` rather than `parse(Int64, string(x))`: the value is already integral, and the
  # round trip through text would only add a way to fail. An out-of-range `BigInt`/`UInt64` raises
  # `InexactError` here, which `validate_default` relabels — a refusal either way.
  x isa Bool && throw(FieldValidationError("a boolean is not an integer default"))
  return Int64(x)
end

# convert string to Float64
function format2float64(x::AbstractString)::Float64
  # `tryparse`, not `parse`: an exponent outside `Float64`'s range (`"1e400"`, `"1e-400"`) passes the
  # grammar and makes `parse` raise a raw `ArgumentError` — it does not return `Inf`. So `nothing`
  # is the out-of-range case, refused inside the taxonomy like the integer arm (#780). The
  # `isfinite` check is the `Real` arm's rule, kept so the arm cannot store a non-finite value
  # whatever the parser does.
  v = tryparse(Float64, _base10_or_refuse(x, "number"))
  (v === nothing || !isfinite(v)) &&
    throw(FieldValidationError("the value '$x' is not a finite number that fits in Float64"))
  return v
end
function format2float64(x::Real)::Float64
  # #614: was the single method `format2float64(x::Union{Int, AbstractString})`. `Int` there was
  # the concrete `Int64` alias, so `Float32`, `Int32`, a `BigInt` and a `Rational` were all refused
  # by a signature that reads as though it accepts "an integer".
  #
  # `Real` also admits `Decimals.Decimal` (`Decimal <: Real`, and `Float64(::Decimal)` is defined),
  # which is new latitude on `FloatField` (and was on `DecimalField` before #1955) and closes an asymmetry: `format2int64`
  # has had a `Decimal` method since long before this, and its float sibling had none.
  x isa Bool && throw(FieldValidationError("a boolean is not a numeric default"))
  v = Float64(x)
  # The finiteness check is what keeps the widening ADDITIVE, and it was missing on the first pass
  # (found in review). `Float64(big"1e400")` does not raise the way `Int64(big(2)^70)` does — it
  # SATURATES to `Inf`, so without this the widening would turn a value `main` refused outright
  # into a silently stored `DEFAULT Inf`. New spellings must not reach a state the old signature
  # could not.
  #
  # It does NOT make `Inf` unrepresentable as a default: a literal `FloatField(default = Inf)` is
  # already a `Float64`, so it satisfies `validate_default`s `default isa expected_type` fast path
  # and never reaches any converter. That hole predates #614 and is left alone here rather than
  # closed as a side effect — this guard is about what THIS change made reachable.
  isfinite(v) || throw(FieldValidationError("$(x) is out of range for a 64-bit float"))
  return v
end

# ── `DecimalField` defaults: an exact `Decimal` (#1955) ─────────────────────────────────────────
# A decimal default was a `Float64` (`format2float64`), while a write binds the caller's text as written
# (`format_number_sql`), so `DecimalField(default = "12345678901234567890.123")` held 1.2345678901234567e19
# and its DDL rendered that. Django's `DecimalField.to_python` gives a `decimal.Decimal`; so does this.
#
# `_BASE10_NUMBER`'s spelling in parts: sign, whole digits, fraction digits, exponent. Read only after
# `is_base10_number` accepted the text, which is what rules out "" and ".".
const _DECIMAL_TEXT_PARTS = r"^([+-]?)([0-9]*)(?:\.([0-9]*))?(?:[eE]([+-]?[0-9]+))?\z"

# PostgreSQL's `NUMERIC` limits, digits before and after the point: no column holds more.
const _NUMERIC_WHOLE_DIGITS = 131072
const _NUMERIC_FRACTION_DIGITS = 16383

"""
    _decimal_of_text(text) -> Union{Decimals.Decimal, Nothing}

The exact `Decimals.Decimal` a number's text spells, or `nothing` for a text that is not a base-10 number
(`_BASE10_NUMBER`: an optional sign, ASCII digits with at most one point, an optional exponent) or one no
`NUMERIC` column holds (PostgreSQL's limits: 131072 digits before the point, 16383 after), which also bounds
the work an exponent asks for. Every digit is kept: the `Decimal` is built from the digits, not through
`parse(Decimals.Decimal, …)`, which under Decimals 0.4 cuts a long fraction to 20 digits and refuses
`"1.23456789e6"`. The form is the one the server readers build (`_pg_numeric`,
`Dialect._parse_sqlite_decimal`): no trailing fractional zeros, never a positive exponent, so `"1.50"` and a
catalog's `1.5` are one value. A `DecimalField`'s `default=` and a catalog decimal default (`format2decimal`,
which adds a write's range rule) and a numeric array element read it (#1955).
"""
function _decimal_of_text(x::AbstractString)::Union{Decimals.Decimal, Nothing}
  s = String(strip(x))
  is_base10_number(s) || return nothing
  m = match(_DECIMAL_TEXT_PARTS, s)::RegexMatch
  fraction = something(m[3], "")
  c = parse(BigInt, something(m[2], "") * fraction)
  iszero(c) && return Decimals.Decimal(0, BigInt(0), 0)
  exponent = m[4] === nothing ? 0 : tryparse(Int, m[4])
  exponent === nothing && return nothing   # a nonzero mantissa past Int's exponent: no column holds it
  q = exponent - length(fraction)
  while q < 0 && iszero(c % 10)
    c = div(c, 10)
    q += 1
  end
  if q > 0
    ndigits(c) + q > _NUMERIC_WHOLE_DIGITS && return nothing
    c *= big(10)^q
    q = 0
  end
  -q > _NUMERIC_FRACTION_DIGITS && return nothing
  return Decimals.Decimal(m[1] == "-" ? 1 : 0, c, q)
end

# The `DecimalField(default=)` converter, and `_coerce_default`'s for a `CDecimal` column (#1955). It takes the
# values a write takes: the number's text on a write's grammar and range rule (`format_number_sql` refuses a value
# a `Float64` cannot hold finitely, so this does too), a `Decimal` or an integer within that range, or a float.
function format2decimal(x::AbstractString)::Decimals.Decimal
  s = _base10_or_refuse(x, "number")
  f = tryparse(Float64, s)
  (f === nothing || !isfinite(f)) && throw(FieldValidationError("the value '$x' is not a finite number"))
  return _decimal_of_text(s)::Decimals.Decimal
end
# Through its digits: the same range rule, and the canonical form (`-0` is `0`).
format2decimal(x::Decimals.Decimal)::Decimals.Decimal = format2decimal(_pg_decimal_text(x))
function format2decimal(x::Integer)::Decimals.Decimal
  x isa Bool && throw(FieldValidationError("a boolean is not a numeric default"))
  isfinite(Float64(x)) || throw(FieldValidationError("$(x) is out of range for a finite number"))
  return Decimals.Decimal(x < 0 ? 1 : 0, BigInt(abs(BigInt(x))), 0)
end
# A float is the decimal its shortest text spells (`0.1` is 0.1, not 0.1000000000000000055…), the value its
# `Float64` default rendered before. Any other `Real` is taken as a `Float64`, as before. `Inf` and `NaN` are refused as
# not finite numbers, the text path's words (#1968): `format2float64`'s "out of range for a 64-bit float" is a
# `FloatField`'s reason, and a `DecimalField` has no 64-bit float to be out of. A finite value past a `Float64`'s range
# (`big"1e400"`) is refused in a decimal's words too, with the bound a number default can take.
function format2decimal(x::Real)::Decimals.Decimal
  _decimal_finite_or_refuse(x)
  isfinite(Float64(x)) || throw(FieldValidationError(
    "a $(typeof(x)) past $(floatmax(Float64)) in magnitude is out of range for a decimal default given as a number"))
  return _decimal_of_text(repr(format2float64(x)))::Decimals.Decimal
end
# A `Float32` or `Float16` is the decimal ITS shortest text spells (#1967): `Float32(0.1)` is `0.1`, as a write of it binds
# (`string(0.1f0)`) and an array element takes it, not the `0.10000000149011612` of its widened `Float64`, a default with
# 17 fraction digits that #1967's bounds would refuse. `format2float64` keeps the finite and range check.
function format2decimal(x::Union{Float16, Float32})::Decimals.Decimal
  _decimal_finite_or_refuse(x)
  format2float64(x)
  return _decimal_of_text(string(x))::Decimals.Decimal
end
_decimal_finite_or_refuse(x::Real)::Nothing =
  isfinite(x) ? nothing : throw(FieldValidationError("$(x) is not a finite number"))


"""
    _decimal_default_bounds(d::Decimal, max_digits, decimal_places) -> Union{Nothing, String}

Why a `DECIMAL(max_digits, decimal_places)` column cannot hold the default `d` (#1967), or `nothing` when it
can: more fraction digits than `decimal_places`, or more whole digits than `max_digits - decimal_places`. These
are the bounds Django's `DecimalValidator` applies. The reason names both bounds. `d` is canonical (a
`format2decimal` result), so a trailing zero is not a digit (`1.230` has two).

PostgreSQL and MySQL round such a default when a row takes it, so the stored value is not the declared one; SQLite
stores it as given, which the declared scale no longer describes; MySQL also rounds it in its catalog, so the
plan re-emitted the `DEFAULT` on every run. `DecimalField` refuses one at declaration, on every engine, so `inspectdb` drops a catalog default that breaks the rule,
with its warning. The planner reads such a default as it is and replaces it with the declared one.
"""
function _decimal_default_bounds(d::Decimals.Decimal, max_digits::Integer, decimal_places::Integer)::Union{Nothing, String}
  # Through the typed reads `_pg_decimal_text` uses: under Decimals 0.4 `q` is an `Integer` slot (#1599).
  c, q = BigInt(d.c), _decimal_exponent(d)
  fraction = q < 0 ? -q : 0
  whole = iszero(c) ? 0 : max(ndigits(c) + (q > 0 ? q : 0) - fraction, 0)
  whole_max = max_digits - decimal_places
  (fraction <= decimal_places && whole <= whole_max) && return nothing
  text = _pg_decimal_text(d)
  return "$text has $fraction fraction digit$(fraction == 1 ? "" : "s") and $whole whole digit$(whole == 1 ? "" : "s"), " *
         "and the column holds at most $decimal_places fraction digit$(decimal_places == 1 ? "" : "s") " *
         "(decimal_places = $decimal_places) and $whole_max whole digit$(whole_max == 1 ? "" : "s") " *
         "(max_digits - decimal_places = $max_digits - $decimal_places)."
end

"""
  validate_default(default, expected_type::Type, field_name::String, converter::Function)

Validate the default value for a field based on the expected type.

# Arguments
- `default`: The default value to be validated.
- `expected_type::Type`: The expected type for the default value.
- `field_name::String`: The name of the field being validated.
- `converter::Function`: A function used to convert the default value if it is not of the expected type.

# Returns
- If the default value is of the expected type, it is returned as is.
- If the default value can be converted to the expected type using the provided converter function, the converted value is returned.
- If the default value is neither of the expected type nor convertible to it, a
  [`FieldValidationError`](@ref) is thrown. (It has never been an `ArgumentError`; the claim was
  stale from before the #231/#239 error taxonomy. Nothing in the repo would have caught it:
  `test_docs_error_type_drift.jl` scans `docs/src` prose and counts raise sites on non-comment
  `src/` lines, and a stale type name in a docstring is neither.)
- If the converter *returns* a value outside `expected_type`, a [`FieldValidationError`](@ref) is
  thrown too (#631). That is a PormG bug rather than a bad default, and the message says so — see
  the carve-out below for why the distinction is worth two messages.

An `InterruptException` or `StackOverflowError` raised *inside* the converter is NOT a bad
default and propagates untouched — see the comment on the carve-out below.
"""
function validate_default(default, expected_type::Type, field_name::String, converter::Function)
  (default isa expected_type) && return default

  converted = try
    converter(default)
  catch e
    # #472: a program-state failure is not "this value is not a valid default". Without this,
    # Ctrl-C during a large `convert_schema_to_models` run reached the caller relabelled as a
    # FieldValidationError — so introspection's warn-and-drop guard would swallow the interrupt,
    # retry the constructor and report a cancelled import as a bad column default. Same carve-out
    # as `_fk_default_or_warn` and the `Model_to_str` render-failure path.
    (e isa InterruptException || e isa StackOverflowError) && rethrow()
    @pormg_debug false
    # #1968: a converter that refuses with a `PormGError` knows why (the grammar, a range, `NUMERIC`'s limits,
    # #1954–#1956), so its text is the message, behind the field's name. Anything else it raises is not a
    # reason written for the caller, and keeps the generic text.
    e isa PormGError && throw(FieldValidationError(_default_refusal(field_name, error_message(e))))
    throw(FieldValidationError("Invalid default value for $field_name. Expected type: $expected_type, got: $(typeof(default)). Please provide a value of type $expected_type."))
  end

  # #631. Until this line the converter's RESULT was returned unchecked, so a converter whose
  # codomain did not match its `expected_type` put a wrong-typed value into the struct slot and the
  # failure surfaced as a raw `MethodError` from `convert` — OUTSIDE this function's `catch`, and so
  # outside the #231/#239 taxonomy. Three converters could do it and all three were live defects:
  # `format_date_sql` on every input (`DateField`, fixed in #631 by giving it
  # `normalize_date_default` instead), and `format_uuid_sql` / `format_json_sql` on `missing`, where
  # both return `missing` into a `Union{String, Nothing}` slot.
  #
  # The hole was named three times before it was closed — `_binary_default_bytes` and `_int_kwarg`
  # in `models/fields.jl`, and `Migrations._coerce_default`'s docstring — each time as a reason for
  # a local workaround. Those workarounds stay; this makes the next one unnecessary.
  #
  # Pair `expected_type` with a converter whose codomain it actually holds. `Int` with
  # `format2int64` (declared `::Int64`) agrees only where `Int === Int64`: on a 32-bit build this
  # check refused a valid width as "a PormG bug". That was `DecimalField`'s `max_digits` /
  # `decimal_places` and `BinaryField`'s String `max_length` until #646 moved all three onto
  # `_int_kwarg`, which converts to `Int` itself — do not route a width keyword back through here.
  (converted isa expected_type) && return converted

  # Deliberately NOT the message above. That one blames the caller's value, which is right when the
  # converter threw and wrong here: the value was accepted and the CONVERTER is at fault, so the
  # text names the returned type and the converter rather than the argument.
  @pormg_debug false
  throw(FieldValidationError("Internal: the default converter for $field_name returned a " *
                             "$(typeof(converted)), which $expected_type cannot hold. The value " *
                             "$(repr(default)) was accepted but could not be stored; this is a " *
                             "PormG bug, please report it."))
end

"""
    _default_refusal(field_name, reason) -> String

The message of a `default=` a converter refused with a reason (#1968): `"Invalid default value for
<field_name>: <reason>"`. The converters written for a default (`normalize_date_default`,
`normalize_time_default`, `normalize_bool_default`, …) already open with that phrase, because
`Migrations._coerce_default` logs their text into its warn-and-drop line, where it stands alone; theirs is
kept as it is, so the phrase is never said twice.
"""
function _default_refusal(field_name::String, reason::String)
  prefix = "Invalid default value for $field_name"
  startswith(reason, prefix) && return reason
  return "$prefix: $reason"
end

function validate_timezone(value::AbstractString, format::AbstractString)
  # Canonicalize a datetime string to one UTC ISO-8601 form (issue #79) so SQLite's lexicographic TEXT comparison
  # matches PostgreSQL: the text is read by the write grammar (`parse_timestamp_text`, #1927: Django's
  # `parse_datetime` regex with PormG's checks), its instant converted to UTC (a naive text is UTC) and written as
  # DATETIME_FORMAT (`yyyy-mm-ddTHH:MM:SS.sss+00:00`).
  #
  # `::AbstractString` and `String(…)` both matter (#598): the signature so `format_timezone_sql` can hand a
  # `SubString` through, and the conversion so the parser sees a `String`. Surrounding whitespace
  # is stripped, as it always was.
  s = String(strip(String(value)))
  # A refused text gets the reason its status names (#1929), and the kind that goes with it: an offset out of range
  # (#79: an hour past 23 or a minute past 59 names no instant) is `:range` in every spelling, `±hh:mm`, `±hhmm` or
  # `±hh`; a text that is not the grammar's shape, or names a date or time that does not exist, is `:format`. Until
  # #1929 a `±hh:mm` tail was range-checked by a regex ahead of the parser, so `garbage+25:00` was `:range` and
  # `…+2500` `:format`; the parser's status decides both now. `format` no longer appears in the text: it named one
  # spelling of a grammar that takes many.
  t = parse_timestamp_text(s)
  t.status == _TS_FORMAT && _names_far_timestamp(s) && _refuse_datetime_year()   # #2035
  t.status == _TS_OK || throw(InvalidValueError(_timestamp_refusal_message(t.status), _timestamp_refusal_kind(t.status)))
  return _canonicalize_datetime_utc(_zoned_of(t))
end

end