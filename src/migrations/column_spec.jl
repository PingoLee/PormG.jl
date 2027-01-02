# ==============================================================================
# CANONICAL COLUMN IR (#507) — THE COMPILER
#
# `makemigrations` used to decide "did this column change?" by comparing two `PormGField` STRUCTS —
# one from the models file, one reconstructed from the live schema by the introspection readers. The
# reader side is lossy by construction: a type map returns exactly ONE struct per rendered type, so
# `CharField` / `URLField` / `SlugField` all come back as one struct, and on SQLite a `BigIntegerField`
# comes back as `sIntegerField`. Struct identity is therefore NOT column identity, and the planner
# grew three comparators plus an escape hatch trying to bridge the gap — #325, #408, #409, #417,
# #437, #498, #503 are all the same bug wearing different clothes.
#
# This file is the bridge, replacing all four: both sides compile to a `ColumnSpec` describing what
# the DATABASE can hold, and the diff runs on that. The reader's lossy struct choice stops mattering
# because **every struct that renders the same compiles the same** — which is true by construction,
# not by coincidence, because `column_spec` renders through `Dialect._get_column_type`, the very
# function the DDL path uses.
#
# WHAT LIVES WHERE (#507 phase 2). The IR itself — `ColumnSpec`, `ColumnDelta`, `CanonicalType` and
# the diff over them — is `src/column_ir.jl`, at layer 1, because `Dialect` renders an ALTER from a
# `ColumnDelta` and is included BEFORE this file. What stays here is everything that has to know what
# a `PormGField` is: the per-engine type parse, the attribute classification, and the compiler. The
# split is by dependency, not by taste — this half calls `Models` and `Dialect`, that half calls
# nothing.
#
# Prior art (checked, not assumed — see the decisions comment on #507):
#   * Prisma Migrate — schema and live database both compile to one `SqlSchema`; a differ produces
#     the steps. "Two compilers, one diff".
#   * Atlas — a per-driver NORMALIZER run on both sides before `Diff`. That is where engine
#     equivalence belongs, and it is why `parse_canonical_type` is per-engine and everything after
#     it is not.
#   * Alembic — `compare_type` is a hook precisely because type equivalence is the one
#     engine-specific part. A closed `CanonicalType` set makes that data instead of a callback.
#   * Django — one skip list in one place (`Field.non_db_attrs`, subtracted by
#     `_field_should_be_altered`), which `NON_DB_ATTRS` below is named after.
#
# PHASE 3 (#522) closed the loop from the other side. The introspection readers compile the catalog
# straight into a `LiveTable` of `ColumnSpec`s (`migrations/introspection.jl`), so the diff never
# passes through a reconstructed `PormGField` at all, and the lossy reverse type maps
# (`sqlite_type_map` / `postgres_type_map`) are gone with the round trip. The one place a struct is
# still chosen FROM a spec is `field_from_spec` at the bottom of this file — `inspectdb`'s compiler,
# which has to write a models file — and it is deliberately not on the diff path, so a choice made
# there can no longer become a schema opinion the planner acts on.
# ==============================================================================

# ── The attribute classification, in ONE place ───────────────────────────────────────────────────
#
# This replaces `_NON_SCHEMA_FIELD_ATTRS` and the two other lists that disagreed with it. Named after
# Django's `Field.non_db_attrs` — *"Attributes that don't affect a column definition. These attributes
# are ignored when altering the field."* — so a reader arriving from Django recognises the concept.
#
# The drift guard in `test/unit/test_column_spec.jl` asserts that every slot of every concrete
# `PormGField` appears in exactly one of these two tuples. A new field slot that the compiler neither
# reads nor classifies fails the suite, instead of silently becoming a column difference nobody meant.

"""
    NON_DB_ATTRS

Field attributes no DDL path expresses, so a difference in one can never be a column change.

  * `blank`, `editable`, `verbose_name`, `related_name`, `how`, `formatter`, `choices` — model-layer
    only. (`choices` is on Django's list too, and was *unclassified* here before #507, which is why a
    declared `CharField(choices = …)` could reach `alter_field`'s "not implemented" warning.)
  * `db_index` — materialized by CREATE/DROP INDEX and planned separately; see `ColumnSpec`.
  * `auto_now`, `auto_now_add`, `auto_add`, `auto_hash` — PormG computes these in Julia on write.
    None is a column DEFAULT and none is a trigger, so introspection always reads them back as the
    constructor default no matter what was declared (#325, #334).
  * `through`, `db_table`, `source_field`, `target_field` — `sManyToManyField` only, which is not a
    physical column at all (`column_spec` refuses it).
  * `size` — `ArrayField`'s element bound (#28). PostgreSQL neither enforces a declared array size nor
    keeps it (`format_type` prints `integer[3]` as `integer[]`), so PormG checks it on write and the
    catalog can never report it back.
  * `max_length_given` — `CharField` only (#1252): whether `max_length` was passed. The column is
    `varchar(max_length)` either way; only a cast or an `output_field` reads it.

`on_update`, `deferrable` and `initially_deferred` were on this list from #507 until **#516** removed
the three keywords outright. There is no slot left to classify — they are gone from `sForeignKey` and
`sOneToOneField`, and `_common_kwargs` refuses them at declaration time instead.
"""
const NON_DB_ATTRS = (:blank, :choices, :db_index, :editable, :verbose_name, :related_name,
                      :how, :formatter, :protocol, :unpack_ipv4,
                      :auto_now, :auto_now_add, :auto_add, :auto_hash,
                      :through, :db_table, :source_field, :target_field, :size, :max_length_given)

"""
    SCHEMA_ATTRS

Field attributes `column_spec` reads. Being here means "the compiler consults it", which is not quite
the same as "a difference in it is a delta" — two entries are read to *resolve* something rather than
to be compared:

  * `db_column` resolves `ColumnSpec.name`, which is excluded from equality (a rename is planned
    elsewhere);
  * `to_table` resolves `ForeignKeyRef.table`, the physical parent — it is never compared on its own,
    which is what stopped every foreign key reporting a difference on every run (#360).

`base_field` (`ArrayField`, #28) is read the way `max_length` is: through the rendered type, which
is the element's type followed by `[]`, so a change of element type or modifier is a type delta.

`generated_from`, `config` and `weights` (`SearchVectorField`, #1032) are read together, through
`Models.generated_sql`: they render the expression a generated column is computed from, which
compiles into the `:default` slot as a `GeneratedExpression`.
"""
const SCHEMA_ATTRS = (:type, :primary_key, :unique, :null, :default, :db_default, :db_column,
                      :max_length, :max_digits, :decimal_places, :base_field,
                      :to, :to_table, :pk_field, :on_delete, :db_constraint,
                      :generated, :generated_always, :auto_increment,
                      :generated_from, :config, :weights)

# ── Type parsing: where engine equivalence lives, once ───────────────────────────────────────────

# Split `varchar(120)` / `decimal(10, 2)` / `bigint` into a lower-cased base and its arguments.
#
# The text AFTER the closing paren is part of the base (#522). PostgreSQL's `format_type` renders a
# datetime precision in the middle — `timestamp(6) with time zone` — and dropping the tail read that
# as a plain `timestamp`, i.e. `CDateTime(false)` for a column that is timezone-aware. Whitespace
# is normalised so the two halves join as one spelling. A rendered type never has a tail, so the
# declared side is unaffected.
function _split_rendered_type(raw::AbstractString)
  s = strip(String(raw))
  open_paren = findfirst('(', s)
  open_paren === nothing && return (lowercase(join(split(s), " ")), Int[])
  head = s[1:prevind(s, open_paren)]
  close_paren = findlast(')', s)
  inner = close_paren === nothing ? s[nextind(s, open_paren):end] :
                                    s[nextind(s, open_paren):prevind(s, close_paren)]
  tail = close_paren === nothing ? "" : s[nextind(s, close_paren):end]
  base = lowercase(join(split(head * " " * tail), " "))
  args = Int[]
  for part in split(inner, ',')
    parsed = tryparse(Int, strip(part))
    parsed === nothing && return (base, Int[])   # a non-numeric modifier: treat as unparameterized
    push!(args, parsed)
  end
  return (base, args)
end

_arg(args::Vector{Int}, i::Int) = length(args) >= i ? args[i] : nothing

# #28: a trailing `[]` — or `[n]`, or several — marks an array. `format_type` prints every array as
# its element type and one `[]`, whatever was declared, so the brackets carry nothing to keep.
const _PG_ARRAY_SUFFIX = r"^(.*?)\s*((?:\[\s*\d*\s*\])+)\s*$"

"""
    parse_canonical_type(raw, conn) -> CanonicalType

Map a SQL type — as `Dialect._get_column_type` renders it for a declared field, or as the catalog
spells it for a live column (`format_type` on PostgreSQL, `PRAGMA table_info` on SQLite) — onto the
closed `CanonicalType` set for `conn`'s engine.

**This is the only place engine equivalence is expressed** — Atlas's per-driver normalizer, run on
both sides before the diff. Since #522 it is also the only type map the readers have: the live
spelling comes here directly, so the catalog aliases below (`int4`, `bigserial`, `character
varying`, `timestamp with time zone`) are not conveniences but the reader's whole vocabulary.
Every collapse below is FORCED by what `Dialect._get_column_type` writes, never chosen for
convenience: two spellings collapse only when PormG renders both as the same string, so the
database genuinely cannot tell them apart. Two spellings PormG writes distinctly must stay
distinct, or a real declaration change would stop being planned — and a catalog spelling PormG
never writes (`character(n)`, an array of an element `ArrayField` cannot declare, `bit(n)`) stays
`CUnsupported` on purpose, so a declared
`CharField` no longer silently equates to a `char(8)` column the way the old reverse map made it.

Unrecognised input degrades to `CUnsupported(lowercased raw)`, which compares by that string — the
behaviour `Dialect._column_signature` had for every type — so an exotic column loses precision, never
correctness, and never aborts `makemigrations`.
"""
function parse_canonical_type(raw::AbstractString, conn::PormGPostgres)::CanonicalType
  # Before `_split_rendered_type`, which would read `character varying(10)[]` as the base
  # `character varying []` with the modifier 10.
  am = match(_PG_ARRAY_SUFFIX, strip(String(raw)))
  if am !== nothing
    element = parse_canonical_type(am[1], conn)
    return element isa _ArrayElementKind ? CArray(element) : CUnsupported(lowercase(strip(String(raw))))
  end
  base, args = _split_rendered_type(raw)
  base in ("smallint", "int2")            && return CInt16()
  base in ("integer", "int", "int4", "serial")         && return CInt32()
  base in ("bigint", "int8", "bigserial")              && return CInt64()
  # PormG has a single float field, so `real`/`float4` is unrepresentable in a model and the
  # precision distinction cannot be declared, let alone changed.
  base in ("float", "float8", "float4", "real", "double precision") && return CFloat64()
  base in ("decimal", "numeric")          && return CDecimal(_arg(args, 1), _arg(args, 2))
  base in ("boolean", "bool")             && return CBool()
  base in ("varchar", "character varying") && return CVarChar(_arg(args, 1))
  base == "text"                          && return CText()
  base == "date"                          && return CDate()
  base in ("timestamptz", "timestamp with time zone")    && return CDateTime(true)
  base in ("timestamp", "timestamp without time zone")   && return CDateTime(false)
  # `timetz` was always folded in here, so its long spelling folds the same way.
  base in ("time", "timetz", "time without time zone", "time with time zone") && return CTime()
  # `interval day to second` and the other field-restricted spellings: PormG renders a bare
  # `interval` and has no way to declare the restriction, so the catalog form is the same column.
  startswith(base, "interval")            && return CInterval()
  base == "uuid"                          && return CUUID()
  base in ("json", "jsonb")               && return CJSON()
  base == "bytea"                         && return CBytes()
  # #28. The SQLite arm below has no counterpart, on purpose: SQLite has no column for these fields
  # (`Dialect.field_to_column` refuses them), so a foreign `INET` declared type is a column PormG did
  # not write and stays `CUnsupported`.
  base == "inet"                          && return CInet()
  base == "cidr"                          && return CCidr()
  base == "tsvector"                      && return CTsVector()   # #1021
  return CUnsupported(lowercase(strip(String(raw))))
end

function parse_canonical_type(raw::AbstractString, ::PormGSQLite)::CanonicalType
  base, args = _split_rendered_type(raw)
  # THE #503 EQUIVALENCE. `sqlite_type_map_reverse` maps BOTH "BIGINT" and "INTEGER" to the literal
  # `INTEGER`, so a foreign key, an IDField, a BigIntegerField and an IntegerField all write the same
  # word and read back as one struct. There is no second spelling for the diff to recover, so
  # collapsing them is forced. This is what made a `db_constraint=false` foreign key rebuild its
  # SQLite table on every makemigrations, forever.
  base in ("integer", "int", "bigint", "int8", "serial", "bigserial") && return CInt64()
  # NOT collapsed into the above, deliberately. PormG writes "SMALLINT" and "INTEGER UNSIGNED"
  # verbatim on SQLite and the reader hands both back verbatim, so a change between them IS
  # observable and must still be planned — even though SQLite gives all three the same INTEGER affinity. The
  # rule is "collapse what the renderer makes indistinguishable", not "collapse what the engine
  # stores alike".
  base == "smallint"                      && return CInt16()
  base == "integer unsigned"              && return CInt32()
  base in ("real", "float", "double", "double precision") && return CFloat64()
  base in ("decimal", "numeric")          && return CDecimal(_arg(args, 1), _arg(args, 2))
  base in ("boolean", "bool")             && return CBool()
  # `TEXT(n)` is what a CharField/URLField/SlugField renders here; bare `TEXT` is what UUIDField,
  # JSONField, TextField and the `else`-arm fields all collapse to through `sqlite_type_map_reverse`.
  base in ("varchar", "char", "character", "text", "nvarchar", "clob") &&
    return _arg(args, 1) === nothing ? CText() : CVarChar(_arg(args, 1))
  base == "date"                          && return CDate()
  # SQLite has no timezone type: `TIMESTAMPTZ` and `DATETIME` both render `DATETIME` through
  # `sqlite_type_map_reverse`, so collapsing those two is forced by the renderer like every other
  # collapse above.
  #
  # `TIMESTAMP` is the ONE case knowingly outside that rule. `DateTimeField(type = "TIMESTAMP")`
  # renders the word verbatim (the reverse map has no key for it) while the default flavour renders
  # `DATETIME`, so PormG does write the two distinctly and the strict rule would keep them apart.
  # They are collapsed anyway, and the reason is the DECLARATION, not affinity: the `type` kwarg is
  # documented as a PostgreSQL choice (`timestamptz` vs `timestamp`), SQLite has no timezone concept
  # for it to express, and refusing the collapse would plan a full table rebuild to swap two names
  # SQLite treats identically for a declaration that never meant anything on this engine. Until
  # #522 the reader could not even see the difference (its type map had no `TIMESTAMP` key); now it
  # can, and the collapse is kept as a decision rather than an accident. (Do not read this as licence
  # for the affinity argument the SMALLINT comment above rejects — that pair IS a PostgreSQL-visible
  # width change; this one is a spelling of the same thing.)
  base in ("datetime", "timestamp", "timestamptz") && return CDateTime(false)
  base == "time"                          && return CTime()
  base == "interval"                      && return CInterval()
  base == "uuid"                          && return CUUID()
  base in ("json", "jsonb")               && return CJSON()
  base == "blob"                          && return CBytes()
  return CUnsupported(lowercase(strip(String(raw))))
end

# MySQL (#1130 phase 4a). Each collapse is forced by `Dialect._get_column_type(::PormGMySQL)`, which writes
# one spelling per canonical type: `BIGINT` for a key, a relation, a `BigIntegerField` and a
# `DurationField` (its microseconds) alike, `INT` for both integer fields, `LONGTEXT` for every text
# field without a length.
#
# Phase 4c (`inspectdb`) adds the spellings PormG does not write that hold the same values, so a schema
# PormG did not create reads as the fields it means: an integer's display width (`int(11)`, which MySQL
# before 8.0.19 printed, and which changes nothing stored); any `datetime(n)` and `time(n)`, the precision
# ignored as PostgreSQL's `timestamp(3)` is; a `timestamp`, which holds the UTC instant PormG's session
# (pinned to UTC) reads and writes as a `datetime`; and `text`, `mediumtext`, `tinytext` as text, a value
# past their bound failing loudly under strict mode. A spelling whose values differ stays `CUnsupported`,
# so it never equals a declaration: an `unsigned` integer (its range), `tinyint(4)`, `mediumint`, `char(10)`
# (it strips trailing spaces), `enum`, `set`, `float` (32 bits), `year`, `bit`, a binary type but `longblob`.
function parse_canonical_type(raw::AbstractString, ::PormGMySQL)::CanonicalType
  base, args = _split_rendered_type(raw)
  width = length(args) <= 1                # a display width, or none
  base == "smallint" && width             && return CInt16()
  base == "int" && width                  && return CInt32()
  base == "bigint" && width               && return CInt64()
  base == "tinyint" && args == [1]        && return CBool()
  base == "double" && isempty(args)       && return CFloat64()
  base == "decimal"                       && return CDecimal(_arg(args, 1), _arg(args, 2))
  base == "varchar"                       && return CVarChar(_arg(args, 1))
  base in ("longtext", "mediumtext", "text", "tinytext") && isempty(args) && return CText()
  base == "date"                          && return CDate()
  base in ("datetime", "timestamp") && width && return CDateTime(false)
  base == "time" && width                 && return CTime()
  base == "char" && args == [36]          && return CUUID()
  base == "json"                          && return CJSON()
  base == "longblob"                      && return CBytes()
  return CUnsupported(lowercase(strip(String(raw))))
end

# ── The compiler ─────────────────────────────────────────────────────────────────────────────────

# Render through the SAME function the DDL path uses. That identity is the whole mechanism: it is why
# "two structs that render the same column compile to the same spec" is true by construction rather
# than by a table someone has to keep in sync.
#
# Guarded, because the IR compiles EVERY column while the old attribute-wise branch rendered none —
# so a field whose `.type` is missing from `postgres_type_map_reverse` (a `KeyError` there) would
# newly abort a `makemigrations` that used to survive. Degrading to the raw `.type` keeps such a
# column comparable with itself, which is exactly the "degrades instead of aborting" the #507
# decision asks of `CUnsupported`.
function _render_column_type(field::PormGField, conn::_SQLEngine)::String
  try
    return Dialect._get_column_type(field, conn)
  catch e
    (e isa InterruptException || e isa StackOverflowError) && rethrow()
    fallback = hasfield(typeof(field), :type) ? String(getfield(field, :type)) : string(nameof(typeof(field)))
    # Reported, not swallowed. Degrading to the declared type string keeps the column comparable with
    # itself, but it means the diff is no longer reasoning about the real column — and dropping that
    # on `@debug`, invisible by default, is the same silent-drop shape this file refuses for the
    # unrendered foreign-key options below (and that #501 closed in the importer).
    @warn "Could not render a column type; the migration diff will compare this column by its " *
          "declared type instead, which may miss a real change" field_type=typeof(field) fallback exception=e maxlog = 1
    return fallback
  end
end

_slot(field::PormGField, name::Symbol, fallback) =
  hasfield(typeof(field), name) ? getfield(field, name) : fallback

function _column_default(field::PormGField, conn::_SQLEngine)::ColumnDefault
  # #496: a `db_default` wins, and it is asked FIRST for two reasons. It is mutually exclusive with
  # `default` at construction, so there is no precedence question to get wrong; and
  # `Dialect.db_default_sql` is where an expression pinned to the other engine raises, so routing
  # the declared side through it makes the engine check unskippable on the diff path too — not only
  # when DDL is finally rendered.
  #
  # The text stored is the CANONICAL one — `canonical_db_default` strips the outer parentheses
  # `db_default_sql` just added for SQLite's grammar, so the IR holds the bare expression on both
  # engines. That is the point rather than a wasted round trip: the live side stores what the
  # catalog reports, and `PRAGMA table_info` reports those same parens already stripped, so passing
  # both sides through one normaliser is what makes the two spellings meet.
  # #1032: a generated column first. It refuses `db_default` and `default` at construction, so the
  # order decides nothing; asking here is what puts the expression in the `:default` slot, where the
  # live side's reader puts what `pg_attrdef` holds for it. Declared generated columns are STORED.
  generated = Models.generated_sql(field)
  generated === nothing || return GeneratedExpression(canonical_db_default(generated), true, nothing)
  db_expr = Dialect.db_default_sql(field, conn)
  db_expr === nothing || return ExpressionDefault(canonical_db_default(db_expr))
  value = _slot(field, :default, nothing)
  value === nothing && return NoDefault()
  field isa Models.sRelationalColumn && (value = Models.held_default(field))   # #2081: a key's is held as text
  return _literal_default(value)
end

"""
    _literal_default(value) -> LiteralDefault

The `LiteralDefault` for a default VALUE, on either side of the diff (#522).

One representation per fact: a `DateTimeField` may hold a naive `DateTime` or a `ZonedDateTime`,
PormG writes both as the same UTC instant (`format_timezone_sql`, #79) and the catalog reads back a
zoned one, so comparing the raw values called one default two different things — a declared naive
`DateTime` never converged with its own live column. Folded to a UTC `ZonedDateTime` here, which is
also what `Dialect` renders for `SET DEFAULT`, so the fold changes no SQL. Everything else is
carried as the constructor stored it; the readers coerce the catalog literal to that same Julia
type per `CanonicalType` (`_coerce_default`, `migrations/introspection.jl`) before calling this.
"""
_literal_default(value::DateTime)::LiteralDefault = LiteralDefault(ZonedDateTime(value, tz"UTC"))
_literal_default(value::ZonedDateTime)::LiteralDefault = LiteralDefault(astimezone(value, tz"UTC"))
_literal_default(value)::LiteralDefault = LiteralDefault(value)

function _column_checks(field::PormGField)::Vector{CheckKind}
  # Built in a fixed order so plain `==` on the vector is a set comparison in practice. Both
  # predicates are `Dialect`'s, so "does this column carry that CHECK" has one definition shared with
  # `field_to_column` and `alter_field`.
  checks = CheckKind[]
  Dialect._requires_non_negative_check(field) && push!(checks, NonNegativeCheck())
  Dialect._requires_byte_length_check(field) && push!(checks, ByteLengthCheck(getfield(field, :max_length)))
  return checks
end

# Identity is one fact on every engine since #1393: `Models._database_generates` — "may the database
# generate this key?", which is `generated`. Each engine's DDL reads it (`Dialect.field_to_column`), the
# write path reads it, and these methods compile it, so the IR cannot disagree with the renderer. What
# stays per engine is the SHAPE of the identity: PostgreSQL's carries `generated_always`, SQLite's and
# MySQL's exist only on a key. `auto_increment` is no input: always `true` since #1334, which refuses
# the keyword, and read by nothing since #1393.
#
# Before #1393 SQLite and MySQL followed their renderers' `sIDField && primary_key`, which ignored
# `generated`: `IDField(generated = false)` was a database-generated key there, and moving a model to it
# planned nothing. It is now an `:identity` delta on every engine — a rebuild on SQLite, a `MODIFY` on
# MySQL — even where `parse_canonical_type` reads the old `INTEGER` and the new `BIGINT` as one type.
function _column_identity(field::PormGField, ::PormGPostgres)::Union{Nothing, ColumnIdentity}
  Models._database_generates(field) || return nothing
  return ColumnIdentity(true, getfield(field, :generated_always)::Bool, false)
end

function _column_identity(field::PormGField, ::PormGSQLite)::Union{Nothing, ColumnIdentity}
  # `INTEGER PRIMARY KEY AUTOINCREMENT`, the rowid alias (`Dialect.field_to_column(::PormGSQLite)`).
  (Models._database_generates(field) && _slot(field, :primary_key, false)::Bool) || return nothing
  return ColumnIdentity(false, false, true)
end

# MySQL (#1130 phase 4a): `field_to_column(::PormGMySQL)` writes `AUTO_INCREMENT` on such a key and
# nowhere else — SQLite's condition — and the reader reads the token back from `EXTRA`.
function _column_identity(field::PormGField, ::PormGMySQL)::Union{Nothing, ColumnIdentity}
  (Models._database_generates(field) && _slot(field, :primary_key, false)::Bool) || return nothing
  return ColumnIdentity(false, false, true)
end

# THE LIVE SIDE'S HALF of the same rule (#522), stated here so the two cannot drift. The SQLite
# reader (`_sqlite_live_table`) compiles `ColumnIdentity(false, false, true)` for a ROWID ALIAS — an
# integer key on the `IDField` arm (`_integer_key_arm`) that SQLite fills itself, which the catalog
# shows as a key with no `origin = 'pk'` index (`_sqlite_rowid_alias`) — and for nothing else (#1393).
# A `BIGINT` key, what `IDField(generated = false)` renders, has that index and compiles none. The
# reader deliberately does NOT read the `AUTOINCREMENT` token: a rowid key without it is still filled
# by SQLite, so it is `IDField()`, the only declaration that could equal it. A TEXT key (what
# `UUIDField(primary_key = true)` renders here) compiles no identity and takes the pragma's `unique`,
# which is this function's and `column_spec`'s answer for that declaration.

function _column_reference(field::PormGField)::Union{Nothing, ForeignKeyRef}
  # `sRelationalColumn` rather than a bare `isa sForeignKey`: the FK/O2O pair is spelled ONCE in
  # `src/models/fields.jl` precisely so a gate cannot silently miss half of it (#408/#409/#418/#437).
  field isa Models.sRelationalColumn || return nothing
  # No CONSTRAINT in the database means nothing for the diff to compare — which is the whole of #503
  # and #408: a `db_constraint = false` key is physically just its integer column, and the live side
  # reads back as exactly that (`sIntegerField` on SQLite, `sBigIntegerField` on PostgreSQL).
  field.db_constraint || return nothing
  return _key_reference(field)
end
# What a key points at, with or without a constraint.
_key_reference(field)::ForeignKeyRef =
  ForeignKeyRef(Models._fk_reference_table(field), Models._fk_target_binding(field), Models.fk_target_column(field),
                Models._foreign_key_on_delete_sql(field.on_delete))

"""
    column_spec(field::PormGField, conn; name = "") -> ColumnSpec

Compile one field into the canonical column description the migration diff runs on (#507).

Applied to the **declared** side of the diff — the field from the models file. The live side has
arrived from the introspection readers as a `ColumnSpec` already (#522, [`LiveTable`](@ref)), so no
struct is reconstructed for it and nothing on that side can be a reader's opinion. The one other
caller is [`live_table`](@ref), the adapter that reads a hand-built `PormGModel` as a live table
for the planner's tests; there the property phase 1 established still holds — two structs that
render the same column compile to the same spec.

Throws `InvalidMigrationError` for a `ManyToManyField`, which is a join table rather than a column on
this model.
"""
function column_spec(field::PormGField, conn::_SQLEngine;
                     name::AbstractString = "")::ColumnSpec
  Models.is_many_to_many_field(field) &&
    throw(InvalidMigrationError("a ManyToManyField declares a join table, not a column, so it has " *
                                "no ColumnSpec (field: $(name === "" ? "<unnamed>" : name))"))
  raw = _render_column_type(field, conn)
  return ColumnSpec(Models.field_db_column(field, String(name)),
                    parse_canonical_type(raw, conn),
                    _slot(field, :null, false)::Bool,
                    _slot(field, :primary_key, false)::Bool,
                    _slot(field, :unique, false)::Bool,
                    _column_default(field, conn),
                    _column_reference(field),
                    _column_checks(field),
                    _column_identity(field, conn),
                    raw)
end

# ── The entry point, and the #69 fail-safe ───────────────────────────────────────────────────────

"""
    _degraded_spec(field, marker; name = "") -> ColumnSpec

The spec for a column the compiler could not compile: every cheap slot read straight off the field,
`CUnsupported(marker)` for the type, no checks and no identity.

**This is how the #69 fail-closed rule is expressed since #507 phase 2.** The rule — *a schema diff
must never answer "equal" because something threw* — used to be spelled as "return `[:type]`", which
worked only because the FK helpers then re-read the fields to decide the constraint action. Phase 2
takes that second opinion away, so the failure path has to produce a *spec*, not a symbol: an action
that reads the delta must still get a truthful-enough delta when half of it could not be built.

Two properties are load-bearing:

  * **Against a spec that DID compile, the diff reports `:type`** — the markers below are not a
    rendered type, so `parse_canonical_type`'s output can never equal them. That is exactly the
    answer the pre-phase-2 fail-safe gave, which is why the plan text does not move.
  * **Two simultaneously failing sides still compare UNEQUAL**, because the caller passes a
    different marker for each. A single shared marker would make them equal and the diff empty —
    fail *open*, silently planning nothing for a column it could not read. That is the one outcome a
    schema diff may never have, so the asymmetry is deliberate rather than incidental.

The reference is reduced to its PRESENCE (`sRelationalColumn` with `db_constraint`), with an
unresolvable target. Presence is what `_fk_constraint_action` needs to tell `:add` from `:drop`; an
unresolvable target then compares unequal to any real one, so a constraint that may have moved is
re-issued rather than assumed intact. `sRelationalColumn`, never a bare `isa sForeignKey` — the
FK/O2O pair is spelled once in `src/models/fields.jl` (#408/#409/#418/#437) — and `sManyToManyField`
is outside that union, which is what keeps a join table from being reported as a column reference.
"""
function _degraded_spec(field::PormGField, conn::_SQLEngine, marker::String;
                        name::AbstractString = "")::ColumnSpec
  reference = (field isa Models.sRelationalColumn && field.db_constraint) ?
              ForeignKeyRef(nothing, nothing, "<unresolved>", nothing) : nothing
  return ColumnSpec(String(name),
                    CUnsupported(marker),
                    _slot(field, :null, false)::Bool,
                    _slot(field, :primary_key, false)::Bool,
                    _slot(field, :unique, false)::Bool,
                    # `_column_default` can RAISE since #496 (a `db_default` pinned to the other
                    # engine), and this function is reached from inside `_spec_or_degraded`'s
                    # `catch` — so an unguarded call would let a second exception escape the
                    # fail-safe and mask the original one. Degrading to `NoDefault()` does not fail
                    # open: the spec already carries `CUnsupported(marker)` for its type, so the
                    # diff reports `:type` and the column is planned as changed regardless of what
                    # the default facet says. Found in review.
                    (try
                       _column_default(field, conn)
                     catch e
                       # The same carve-out `_spec_or_degraded` and `Model_to_str`'s render-failure
                       # path both make: interrupted or corrupted program state is not "this
                       # default is unrepresentable", so Ctrl-C during a large read must abort
                       # rather than be swallowed into a `NoDefault()`. A bare `catch` here would
                       # have eaten it; flagged in the delta review.
                       (e isa InterruptException || e isa StackOverflowError) && rethrow()
                       NoDefault()
                     end),
                    reference,
                    CheckKind[],
                    nothing,
                    marker)
end

# `column_spec` is total for every field the planner can actually reach — `_render_column_type`
# already guards the one lookup that can raise, and `_column_reference` only touches slots every
# `sRelationalColumn` carries. This wrapper is therefore for the UNFORESEEN failure, which is the
# only kind worth a fail-safe: it reports the column as changed and says why, out loud.
#
# `InterruptException` and `StackOverflowError` are rethrown: those signal interrupted or corrupted
# program state rather than an ordinary comparison failure, and a `StackOverflowError` here would be
# a symptom of the `getproperty` recursion of #108.
#
# A `ManyToManyField` reaching here degrades instead of raising, and that is a knowing trade: the
# deliberate refusal in `column_spec` stays the guard for direct callers, while every planner call
# site filters m2m upstream (`_alter_table_fields` skips it, `_add_constrains` and `_add_new_field`
# early-return). It is also strictly safer than what it replaced — `sManyToManyField` has no
# `db_constraint` slot at all, so the pre-phase-2 `_fk_constraint_action` would have raised a
# `FieldError` on the same input.
function _spec_or_degraded(field::PormGField, conn::_SQLEngine,
                           marker::String; name::AbstractString = "")::ColumnSpec
  try
    return column_spec(field, conn; name = name)
  catch e
    # `BackendCapabilityError` joins the rethrow list for #496, and it is a different KIND of
    # exception from the two above it — not corrupted program state, but a user contract violation
    # this wrapper must not launder. It means a `db_default` is pinned to the other engine, which is
    # foreseen and has exactly one remedy (name this engine's spelling, or `nothing`). Degrading it
    # would turn a precise, actionable refusal into a silent `CUnsupported` column, and
    # `makemigrations` would then plan DDL for a column whose default it had just refused to render.
    # That is the opposite of what the fail-safe is for: this wrapper's own comment above says it
    # exists for the UNFORESEEN failure.
    #
    # The rethrow is a TYPE catch, and it is correctly scoped today by fact rather than by
    # construction: `db_default_sql` is the only `BackendCapabilityError` producer reachable from
    # `column_spec` (the others — `ToChar`, window frames, JSONB lookups, `unaccent` — are all
    # query-builder paths). If a type renderer ever grew one, it would abort `makemigrations` where
    # it used to degrade, so a new throw of this type under `column_spec` needs a look at this line.
    (e isa InterruptException || e isa StackOverflowError || e isa BackendCapabilityError) && rethrow()
    @warn "Could not compile a column for the migration diff; treating it as changed so a " *
          "migration is generated" column=(name === "" ? "<unnamed>" : name) field_type=typeof(field) exception=e
    return _degraded_spec(field, conn, marker; name = name)
  end
end

"""
    column_delta(new_field, old_field, conn; name = "", old_name = name) -> ColumnDelta

Compile both fields and report what differs — the one entry point the planner's field diff uses.

An empty delta means the two fields describe the same physical column, whatever structs they are.
Everything the plan then does about that column is a function of the returned [`ColumnDelta`](@ref)
and nothing else (#507 phase 2): which ALTER fragments `Dialect.alter_field` emits, whether
`_fk_constraint_action` says `:add` / `:drop` / `:repoint` / `:none`, and whether a rename carries an
alteration behind it.

`old_name` is the column the LIVE side is spelled with, and it differs from `name` for exactly one
caller: the rename branch. That is not bookkeeping — it is a fact the actions need. Several
statements in `Dialect.alter_field` name a constraint they can only learn by ASKING the catalog
(`get_constraints_unique`, `get_constraints_pk`, the two CHECK lookups), and at plan time nothing has
run yet, so the catalog still knows the column by its PRE-rename name. Carrying both names in the
specs is what lets the renderer ask the right question without being told twice; `ColumnSpec.name` is
excluded from equality, so a differing name never manufactures a delta.

**Fails SAFE, not open (#69).** "Equal" means "no change", so a real change whose comparison raised
would be silently dropped and no migration generated. A side that cannot be compiled therefore
degrades to [`_degraded_spec`](@ref) — which reports `:type` against anything real, exactly the
pre-phase-2 answer — rather than aborting or comparing equal.
"""
function column_delta(new_field::PormGField, old_field::PormGField,
                      conn::_SQLEngine;
                      name::AbstractString = "",
                      old_name::AbstractString = name)::ColumnDelta
  new_spec = _spec_or_degraded(new_field, conn, "<uncompilable:new>"; name = name)
  old_spec = _spec_or_degraded(old_field, conn, "<uncompilable:old>"; name = old_name)
  return ColumnDelta(new_spec, old_spec, column_delta(new_spec, old_spec))
end

# ══════════════════════════════════════════════════════════════════════════════════════════════
# THE LIVE SIDE (#522, phase 3 of #507)
#
# The readers used to reconstruct a `PormGField` from the catalog through a type map that returned
# ONE struct per rendered type, and only then compiled that struct into a `ColumnSpec`. Phase 1 made
# the lossiness stop mattering; phase 3 removes the round trip: the readers produce `LiveTable`s of
# `ColumnSpec`s and the planner diffs against those. What is left below is the vocabulary of that
# live side, the adapter that lets a `PormGModel` still stand in for one, and the ONE remaining
# place a struct is chosen from a spec — `inspectdb`, which has to write a models file.
# ══════════════════════════════════════════════════════════════════════════════════════════════

"""
    LiveComposite

One model-level index as the catalog holds it (#161): the live `name`, the key `columns` in index
order (physical names), whether it is `unique`, and whether a table `constraint` backs it rather
than a bare `CREATE [UNIQUE] INDEX`.

`constraint` is PostgreSQL `pg_constraint.contype = 'u'` or SQLite `pragma_index_list.origin = 'u'`
— what Django's `unique_together` and a table-level `UNIQUE (a, b)` produce. It changes how the
index is dropped (`ALTER TABLE … DROP CONSTRAINT` on PostgreSQL, a table rebuild on SQLite, whose
`sqlite_autoindex_*` cannot be dropped at all) and whether it survives an SQLite rebuild (it does
not: `rebuild_table` renders no table-level constraint). It does NOT change identity: a declared
`UniqueConstraint` is satisfied by either backing, so an adopted Django constraint is never
duplicated by a second index over the same columns.

What reaches this struct is exactly what PormG can re-emit — a readers' contract, stated on
[`_pg_composite_indexes`](@ref) and [`_sqlite_composite_indexes`](@ref). A UNIQUE `INCLUDE` index is
never read, so it is never matched, never dropped and never renamed; nor is an access method outside
[`INDEX_METHODS`](@ref), or a unique index with a method, a descending member, a non-default class or
a payload. Since #934 a unique partial or functional one is read, as SQL text, like the non-unique
kind; and a non-unique `INCLUDE` index is read (PostgreSQL only — SQLite has none), its payload
columns in `include`; the payload makes it advanced.

Since #29 part 2 a functional, partial, explicitly-collated or `NULLS`-placed index IS read, as
SQL text: its `expressions` are the catalog's own element texts (when any member is an expression or
carries a `COLLATE` or a `NULLS` placement other than its direction's default — on SQLite also when
the stored members hash to the index's own marker; `columns` is then empty) and its `condition` is the `WHERE` text. Such an index is matched
by the hash in its `pormg:index:<hash>` marker or by canonical text, never by comparing PostgreSQL's
rewritten text with a declaration.

Since #29 a non-unique index may also be ADVANCED — another access `method`, a `descending` member,
or an operator class other than the column's default. Each member's class is recorded by name in
`opclasses` (PostgreSQL's `opcname`; `nothing` on SQLite, which has none) beside whether it is the
default (`opclass_default`), so a declaration that names a default class explicitly still matches.
`marker` is the `pormg:index` ownership marker when the index carries one and `comment` the whole
PostgreSQL comment it sits in. An advanced index without a marker was made by hand: it can be
adopted, never dropped (see [`composite_is_owned`](@ref)).

The arities partition with the column readers, so no index has two owners: a non-unique index here
has more than one column, or is advanced, or carries the marker (any other one-column index is
`db_index`, whose readers refuse every advanced shape and every marked index); a constraint-backed
unique one has more than one column (one column is the field's `unique`), and a bare unique index
may have one — nothing else reads that shape, and it is what a one-field `UniqueConstraint`
materializes.
"""
struct LiveComposite
  name::String
  columns::Vector{String}
  unique::Bool
  constraint::Bool
  method::String
  descending::Vector{Bool}
  opclasses::Vector{Union{String, Nothing}}
  opclass_default::Vector{Bool}
  marker::Union{String, Nothing}
  comment::Union{String, Nothing}
  # #29 part 2. `expressions`: the catalog's own element texts, when a member is an expression or
  # carries an explicit `COLLATE` — `columns`, `descending`, `opclasses` and `opclass_default` are then
  # empty, because the text holds all of it. `condition`: a partial index's `WHERE` text.
  expressions::Vector{String}
  condition::Union{String, Nothing}
  # #934: a covering index's `INCLUDE (…)` payload columns, in catalog order. PostgreSQL only.
  include::Vector{String}
end
# Every reader before #29 part 2, and most test fixtures: no SQL text or payload unless given by keyword.
LiveComposite(name::AbstractString, columns::Vector{String}, unique::Bool, constraint::Bool,
              method::AbstractString, descending::Vector{Bool}, opclasses::Vector{Union{String, Nothing}},
              opclass_default::Vector{Bool}, marker::Union{AbstractString, Nothing},
              comment::Union{AbstractString, Nothing};
              expressions::Vector{String} = String[], condition::Union{AbstractString, Nothing} = nothing,
              include::Vector{String} = String[]) =
  LiveComposite(String(name), columns, unique, constraint, String(method), descending, opclasses,
                opclass_default, marker === nothing ? nothing : String(marker),
                comment === nothing ? nothing : String(comment), expressions,
                condition === nothing ? nothing : String(condition), include)
# A plain b-tree composite — every reader before #29, and most test fixtures.
LiveComposite(name::AbstractString, columns::Vector{String}, unique::Bool, constraint::Bool) =
  LiveComposite(String(name), columns, unique, constraint, "btree", fill(false, length(columns)),
                Union{String, Nothing}[nothing for _ in columns], fill(true, length(columns)),
                nothing, nothing)

"""
    composite_holds_text(c) -> Bool

Whether a live or declared composite's definition holds SQL text — an expression member or a
`WHERE` condition (#29 part 2). Such an index is owned through the hashed marker
`pormg:index:<hash>` ([`index_text_marker`](@ref)), and matched by it.
"""
composite_holds_text(c)::Bool = !isempty(c.expressions) || c.condition !== nothing

"""
    composite_is_advanced(c) -> Bool

Whether a live or declared composite is more than plain b-tree: another access method, a descending
member, a non-default operator class (#29), an expression or a condition (#29 part 2). Advanced
indexes are owned through the `pormg:index` marker; plain ones through the models file alone.
"""
composite_is_advanced(c::LiveComposite)::Bool =
  c.method != "btree" || any(c.descending) || !all(c.opclass_default) || composite_holds_text(c) ||
  !isempty(c.include)

"""
    composite_is_owned(c::LiveComposite) -> Bool

Whether PormG may plan `c` away when no declaration matches it. A plain composite always — the
models file is the schema (#161). An advanced one only when it carries the `pormg:index` marker:
PormG created it, so a declaration that no longer names it means it should go. A hand-made GIN
index has no marker and is never dropped for being undeclared — the CHECK rule (#742).
"""
composite_is_owned(c::LiveComposite)::Bool = !composite_is_advanced(c) || c.marker !== nothing

"""
    LiveCheck

One named table-level CHECK as the catalog holds it (#742): its `name`, the bare condition `sql` —
PostgreSQL's `pg_get_constraintdef` text without the `CHECK ( … )` around it, or SQLite's source
text with the marker comment removed — and the ownership `marker` PormG stored beside it
(`pormg:check:<hash>`), or `nothing` when a hand-written CHECK carries none.

`marker` decides everything the planner does with it. A declared `CheckConstraint` of the same name
is unchanged when the marker is the hash of its condition, or when the two canonical texts agree
(the adoption case: `inspectdb` wrote the condition from this very text). A live CHECK with a marker
that no declaration names is PormG's, and is dropped; one without a marker is never planned away.

PormG's own column CHECKs — the `>= 0` of a positive-integer field, a `BinaryField`'s byte bound — are
never a `LiveCheck`: they are column facts, carried in `ColumnSpec.checks`.

`comment` is the constraint's whole PostgreSQL comment, marker included, or `nothing` (SQLite has no
comments). Adopting a CHECK writes PormG's marker AFTER it, so a comment a DBA wrote is kept.
"""
struct LiveCheck
  name::String
  sql::String
  marker::Union{String, Nothing}
  comment::Union{String, Nothing}
end
LiveCheck(name::AbstractString, sql::AbstractString, marker::Union{AbstractString, Nothing}) =
  LiveCheck(String(name), String(sql), marker === nothing ? nothing : String(marker), nothing)

"""
    LiveTable

One table as the introspection readers describe it (#522): its catalog `name`, its `columns` as
[`ColumnSpec`](@ref)s in physical order, the single-column non-unique `indexes` it carries
(physical column ⇒ EVERY live index name over it, sorted — empty when only the fact of an index is
known), and its
model-level `composites` ([`LiveComposite`](@ref)), which `inspectdb` reproduces as `Models.Index` /
`Models.UniqueConstraint` and the planner diffs against the declared ones (#161).

This is the LIVE side of every migration diff: the readers compile the catalog straight into it and
`get_migration_plan` diffs the declared `PormGField`s against its specs, so no `PormGField` is ever
reconstructed on the way to a plan. It is also the one input `inspectdb` needs —
[`model_from_live`](@ref) compiles a `PormGModel` from it through [`field_from_spec`](@ref).

`db_index` lives here and not in `ColumnSpec` for the reason recorded on that struct: an index is
not part of the column, and on SQLite a non-empty column delta means a rebuild that re-emits every
index (#82/#325). Read `haskey(indexes, col)` for the flag and the value for the names the planner's
`DROP INDEX` needs; an empty vector routes that lookup through `get_constraints_index`, as before.

A vector because a column can carry the same index more than once (#1341): the readers' filter
admits only a plain, non-unique, non-partial, non-expression b-tree over one column with the default
order, operator class and collation, so two names under one column ARE two copies of one
definition. A map holding one name per column hid every copy but one — the planner never reported
them, and removing `db_index` dropped only the copy it happened to hold.
"""
struct LiveTable
  name::String
  columns::OrderedDict{String, ColumnSpec}
  indexes::Dict{String, Vector{String}}
  composites::Vector{LiveComposite}
  # #742: the table's named CHECKs other than PormG's own column CHECKs — see [`LiveCheck`](@ref).
  # Every rebuild of a `LiveTable` must carry it (`_retarget_references` does): one that dropped it
  # would read every declared CHECK as missing. Hence no constructor that takes `composites` but
  # defaults this — a copy has to name it.
  checks::Vector{LiveCheck}
end

LiveTable(name::AbstractString, columns::OrderedDict{String, ColumnSpec},
          indexes::Dict{String, Vector{String}}) =
  LiveTable(String(name), columns, indexes, LiveComposite[], LiveCheck[])

"""
    DeclaredComposite

One model-level index as the models file declares it, compiled to physical terms (#161) — the
declared-side twin of [`LiveComposite`](@ref). `name` is the one PormG creates it under: the
declaration's own `name=` when it has one (`explicit`), else [`composite_index_name`](@ref).

`explicit` is what decides a rename. Identity is `(unique, columns)` and never the name, so a derived
name accepts whatever the live index is called — a table renamed under #615 keeps its
`<old>_a_b_uniq`, and that must not read as a different index. Only a name the developer WROTE is a
fact the planner has to make true.

`auto` marks the synthesized `ManyToManyField` join table's own index, which keeps the statement and
step label it has always been created with.
"""
struct DeclaredComposite
  name::String
  columns::Vector{String}
  unique::Bool
  explicit::Bool
  auto::Bool
  method::String
  descending::Vector{Bool}
  opclasses::Vector{Union{String, Nothing}}
  # #29 part 2: the declared SQL text — see `Models.Index`. `columns` is empty beside `expressions`.
  expressions::Vector{String}
  condition::Union{String, Nothing}
  # #934: the declared `include` payload, as physical column names.
  include::Vector{String}
end
DeclaredComposite(name::AbstractString, columns::Vector{String}, unique::Bool, explicit::Bool, auto::Bool,
                  method::AbstractString, descending::Vector{Bool}, opclasses::Vector{Union{String, Nothing}},
                  expressions::Vector{String} = String[], condition::Union{AbstractString, Nothing} = nothing,
                  include::Vector{String} = String[]) =
  DeclaredComposite(String(name), columns, unique, explicit, auto, String(method), descending, opclasses,
                    expressions, condition === nothing ? nothing : String(condition), include)
# A plain b-tree composite: every `UniqueConstraint`, the join-table index, a plain `Index`.
DeclaredComposite(name::AbstractString, columns::Vector{String}, unique::Bool, explicit::Bool, auto::Bool) =
  DeclaredComposite(String(name), columns, unique, explicit, auto, "btree", fill(false, length(columns)),
                    Union{String, Nothing}[nothing for _ in columns])

composite_is_advanced(d::DeclaredComposite)::Bool =
  d.method != "btree" || any(d.descending) || any(!isnothing, d.opclasses) || composite_holds_text(d) ||
  !isempty(d.include)

"""
    composite_marker(d::DeclaredComposite) -> Union{String, Nothing}

The ownership marker PormG writes beside the index `d` declares: the hashed
`pormg:index:<hash>` when its definition holds SQL text, the bare `pormg:index` when it is otherwise
advanced, `nothing` for a plain composite (#29).
"""
composite_marker(d::DeclaredComposite)::Union{String, Nothing} =
  composite_holds_text(d) ? index_text_marker(d.expressions, d.condition) :
  composite_is_advanced(d) ? INDEX_MARKER : nothing

"""
    composite_shape_matches(live::LiveComposite, d::DeclaredComposite; columns = live.columns) -> Bool

Whether a live index IS the declared one: unique or not, the same columns in the same order, and —
since #29 — the same access method, the same direction per member and the same operator class per
member. A declared `nothing` class is satisfied by the column's default whatever its name, and a
named one by that name alone, so `opclasses = ("jsonb_ops",)` matches a GIN index built with the
default class it names. The name is never part of it (see [`DeclaredComposite`](@ref)). `columns`
is the live side in the declared model's terms — the planner maps a renamed column first.
"""
function composite_shape_matches(live::LiveComposite, d::DeclaredComposite;
                                 columns::Vector{String} = live.columns,
                                 include::Vector{String} = live.include)::Bool
  (live.unique == d.unique && live.method == d.method) || return false
  # #934: the payload is part of the index, in order, as PostgreSQL stores it — in the declared
  # model's terms, like `columns`.
  include == d.include || return false
  if !isempty(d.expressions)
    # The members are text, so only the text can say whether they match. A live index that happens
    # to read as plain columns (`expressions = ("a", "b DESC")`) is still matched by its marker.
    return _composite_text_matches(live, d)
  end
  # A declaration over fields never claims an expression index, and a plain one never a partial one.
  isempty(live.expressions) || return false
  (live.condition === nothing) == (d.condition === nothing) || return false
  (columns == d.columns && live.descending == d.descending) || return false
  for (k, want) in enumerate(d.opclasses)
    ok = want === nothing ? live.opclass_default[k] : live.opclasses[k] == want
    ok || return false
  end
  return d.condition === nothing || _composite_text_matches(live, d)
end

# #29 part 2: SQL text is matched by the hash in the live marker — PostgreSQL stores a rewritten form,
# so the text cannot be compared with the declaration — or, failing that, by canonical text: the
# adoption case, where `inspectdb` wrote the declaration from the catalog's own text. The
# `_diff_checks` rule, applied to an index.
_composite_text_matches(live::LiveComposite, d::DeclaredComposite)::Bool =
  (live.marker !== nothing && live.marker == index_text_marker(d.expressions, d.condition)) ||
  (_canonical_texts(live.expressions) == _canonical_texts(d.expressions) &&
   _canonical_text(live.condition) == _canonical_text(d.condition))

# #1368: in `_comparable_sql_text`'s form, so a double-quoted portable name matches the bare one.
_canonical_text(::Nothing) = nothing
_canonical_text(s::AbstractString)::String = _comparable_sql_text(s)
_canonical_texts(v::AbstractVector{<:AbstractString})::Vector{String} = String[_comparable_sql_text(s) for s in v]

"""
    composite_index_name(table, columns, unique) -> String

The name PormG derives for a model-level index that declares none: `<table>_<cols>_uniq` for a
`UniqueConstraint`, `<table>_<cols>_idx` for an `Index` — physical table and column names, joined
by `_`, case kept. One spelling for the create path and the diff alike.
"""
composite_index_name(table::AbstractString, columns::Vector{String}, unique::Bool;
                     descending::AbstractVector{Bool} = Bool[], method::AbstractString = "btree")::String =
  "$(table)_$(join((get(descending, k, false) ? c * "_desc" : c for (k, c) in enumerate(columns)), "_"))" *
  "$(method == "btree" ? "" : "_" * method)_$(unique ? "uniq" : "idx")"

"""
    declared_composites(model::PormGModel) -> Vector{DeclaredComposite}

Every model-level index `model` declares, in physical terms: the synthesized `ManyToManyField` join
table's unique index first, then each `UniqueConstraint`, then each `Index`, in declaration order.

The join-table index counts as DERIVED (`explicit = false`) although it carries a fixed name. PormG
chose that name, not the developer, and a join table adopted from Django keeps Django's own
`…_uniq` constraint — reading PormG's spelling as intent would plan a rename on every such table.
"""
function declared_composites(model::PormGModel)::Vector{DeclaredComposite}
  out = DeclaredComposite[]
  table = String(model_table_name(model))
  auto = model.cache.many_to_many_auto
  if auto !== nothing
    push!(out, DeclaredComposite(auto.unique_index, String[auto.owner_column, auto.related_column],
                                 true, false, true))
  end
  # Each `UniqueConstraint`, then each `Index` — one typed loop per slot (#1687).
  for decl in model.cache.unique_constraints
    cols = String[Models.model_column(model, f) for f in decl.fields]
    given = decl.name
    name = given === nothing ? composite_index_name(table, cols, true) : given
    # #934: a partial or functional UniqueConstraint carries its text, and with it the hashed marker
    # (`composite_marker`) — a plain one is the plain composite it always was.
    push!(out, DeclaredComposite(name, cols, true, given !== nothing, false, "btree",
                                 fill(false, length(cols)), Union{String, Nothing}[nothing for _ in cols],
                                 copy(decl.expressions), decl.condition))
  end
  for decl in model.cache.composite_indexes
    cols = String[Models.model_column(model, f) for f in decl.fields]
    # A text-holding Index always has a name (its constructor requires one).
    given = decl.name
    name = given === nothing ?
      composite_index_name(table, cols, false; descending = decl.descending, method = decl.method) :
      given
    push!(out, DeclaredComposite(name, cols, false, given !== nothing, false, decl.method,
                                 copy(decl.descending), copy(decl.opclasses),
                                 copy(decl.expressions), decl.condition,
                                 String[Models.model_column(model, f) for f in decl.include]))
  end
  return out
end

# `cache.index` holds a column's live index names (`model_from_live`, a vector since #1341); a column
# missing from it is one where only the fact of an index is known.
_index_name_list(::Nothing)::Vector{String} = String[]
_index_name_list(names::Vector{String})::Vector{String} = sort(names)

"""
    live_table(model::PormGModel, conn) -> LiveTable

A `PormGModel` read as a description of a LIVE table — the adapter behind
`get_migration_plan(::Vector{PormGModel}, …)`.

It is the declared-side compiler applied to a model: every physical column is compiled with
`_spec_or_degraded` under the `<uncompilable:old>` marker (the #69 fail-safe keeps its asymmetry —
a live column that cannot be compiled must still compare UNEQUAL to a declared one), `db_index`
plus `cache.index` fill `indexes`, and [`declared_composites`](@ref) fills `composites` — as bare
indexes, since that is what PormG itself creates, an advanced one (#29) carrying the `pormg:index`
marker PormG writes beside it unless `cache.composite_index_owners` (a model `inspectdb` read)
records the live index's own. Not a second
representation of the schema: the planner's unit tests and the golden plan corpus hand-build the
live side as models, and this is what lets them keep doing so while `makemigrations` itself never
builds one. A `ManyToManyField` is skipped, as it is a join table and not a column.

The composites go through the planner's own compiler on purpose. This adapter used to hand-roll
them from `cache.composite_indexes` alone — field keys where the catalog holds physical columns,
no `UniqueConstraint`, and `String(ix.name)`, which throws on the `name = nothing` every derived
declaration carries.
"""
function live_table(model::PormGModel, conn::_SQLEngine)::LiveTable
  columns = OrderedDict{String, ColumnSpec}()
  indexes = Dict{String, Vector{String}}()
  live_index_names = model.cache.index
  for (key, field) in model.fields
    Models.is_many_to_many_field(field) && continue
    field_key = String(key)
    col = String(strip(Models.field_db_column(field, String(strip(field_key, '"'))), '"'))
    columns[col] = _spec_or_degraded(field, conn, "<uncompilable:old>"; name = col)
    # The planner only ever asks about a NON-key column's index (a key's index is the key), so a
    # primary key is not recorded here — `IDField` defaults `db_index = true` and would otherwise
    # read as an index the catalog does not list separately.
    if _slot(field, :db_index, false) === true && _slot(field, :primary_key, false) !== true
      names = get(live_index_names, field_key, get(live_index_names, col, nothing))
      indexes[col] = _index_name_list(names)
    end
  end
  # #29: an advanced declaration reads back as PormG created it — marked, with each named class
  # recorded by name and every unnamed one as the default — unless the model was READ from a database
  # (`_attach_composite_indexes!`), which records each advanced index's own marker and comment: a
  # hand-made index read back as marked would be planned away the moment its declaration went.
  owners = model.cache.composite_index_owners
  ownership(d) = !composite_is_advanced(d) ? (nothing, nothing) :
                 haskey(owners, d.name) ? owners[d.name] :
                 (composite_marker(d), composite_marker(d))
  composites = LiveComposite[
    LiveComposite(d.name, d.columns, d.unique, false, d.method, copy(d.descending), copy(d.opclasses),
                  Bool[o === nothing for o in d.opclasses], ownership(d)...;
                  expressions = copy(d.expressions), condition = d.condition, include = copy(d.include))
    for d in declared_composites(model)]
  # #742: a model read as a live table holds its declared CHECKs as PormG created them — owned, with
  # the marker of their own condition — so a model diffed against itself plans nothing.
  checks = LiveCheck[LiveCheck(c.name, c.condition, check_marker(c.condition))
                     for c in Models.declared_check_constraints(model)]
  return LiveTable(String(model_table_name(model)), columns, indexes, composites, checks)
end

"""
    column_delta(new_field, old_spec::ColumnSpec, conn; name = "") -> ColumnDelta

The planner's entry point since #522: the declared side is a `PormGField` and compiles here, the
live side arrived from the readers already compiled, so nothing is reconstructed for it. The live
spec's own `name` is the catalog column — on a rename, the PRE-rename one — which is exactly what
`delta.old_spec.name` has to carry (see the field/field method above for why that matters), so
there is no `old_name` to thread any more.
"""
function column_delta(new_field::PormGField, old_spec::ColumnSpec,
                      conn::_SQLEngine;
                      name::AbstractString = "")::ColumnDelta
  new_spec = _spec_or_degraded(new_field, conn, "<uncompilable:new>"; name = name)
  old_spec = _in_declared_case(new_spec, old_spec, conn)
  return ColumnDelta(new_spec, old_spec, column_delta(new_spec, old_spec))
end
# The live side with its parent's column spelled as the declared side spells it, where the engine reads both as one name.
function _in_declared_case(new_spec::ColumnSpec, old_spec::ColumnSpec, conn::_SQLEngine)::ColumnSpec
  ref, live = new_spec.reference, old_spec.reference
  (ref === nothing || live === nothing || ref.column == live.column || !_column_names_ignore_case(conn) ||
   lowercase(ref.column) != lowercase(live.column)) && return old_spec
  s = old_spec
  return ColumnSpec(s.name, s.type, s.nullable, s.primary_key, s.unique, s.default, ForeignKeyRef(live.table, live.binding, ref.column, live.on_delete),
                    s.checks, s.identity, s.raw)
end

# ── Lossy column changes (#803) ──────────────────────────────────────────────────────────────────
#
# The destructive guard reads the plan's SQL text, so it sees a `DROP` and nothing that merely
# NARROWS a column. What a column change can do to the rows already in it is a fact about the
# delta — the old and new `CanonicalType`, the nullability, the CHECKs — so it is classified here,
# from the `ColumnDelta` alone, and never from rendered SQL. `_plan_column_change!` is the one site
# that turns a delta into an action, so it is the one site that records a finding.
#
# A finding is one of three classes, and the class — not the kind — decides what `migrate` does:
#
#   * `:rows`    — the ALTER FAILS on some existing rows (a NULL under SET NOT NULL, a value too long
#                  for the new VARCHAR). The whole plan rolls back, so nothing is lost; what is
#                  missing is the warning. `dry_run` and `migrate` count the offending rows first, and
#                  `migrate` refuses a plan with any. No opt-in can make those rows fit, so
#                  `destructive = true` does not bypass it.
#   * `:silent`  — the ALTER succeeds and CHANGES data (a lower NUMERIC scale rounds). That is data
#                  loss by another route, so it takes the destructive guard's opt-in.
#   * `:refused` — the engine cannot apply the ALTER as rendered at all (a pair PostgreSQL has no
#                  automatic cast for, in a plan that carries no `USING` — since #828 only a plan
#                  written before the renderer wrote one).
#
# Engine asymmetry, stated once. PostgreSQL enforces a VARCHAR length, an integer width and a NUMERIC
# precision, and casts on ALTER. SQLite enforces none of the three — its rebuild's `INSERT … SELECT`
# copies any value into any column — so a narrowing there loses nothing, and the IR's SQLite
# `IntegerField → PositiveIntegerField` (`CInt64 → CInt32`, both INTEGER affinity) must not read as
# one. What SQLite does enforce is NOT NULL and a CHECK, and what it does change is text under a
# numeric affinity (`'0042'` stores as `42`, `docs/src/fields.md`).

"""
    LossyAlter

One column change in a migration plan that can fail on, or silently change, rows already in the
table (#803). `makemigrations` records each one from the column's `ColumnDelta` and writes it into
the plan's header; [`dry_run`](@ref) lists them and [`migrate`](@ref) acts on them.

- `kind` — a key of [`LOSSY_ALTER_KINDS`](@ref), e.g. `:set_not_null`, `:varchar_length`,
  `:decimal_scale`.
- `table`, `column` — the names the live catalog knows **before** the plan runs, so a renamed column
  is reported under its old name. For a table-level constraint (`:add_composite_unique`,
  `:add_check`) `column` holds the constraint's name.
- `old_type`, `new_type` — the two column types as rendered; `old_type` is empty for a column the
  plan adds (`:add_not_null`).
- `bound`, `scale` — the limit the pre-check compares against (a VARCHAR length, an integer width in
  bits, whole digits and scale, a byte bound), or `nothing`.
- `rows` — how many existing rows the change would fail on, filled in by `dry_run` / `migrate` for the
  `:rows` class; `nothing` until counted, and always `nothing` for the other classes. A finding the
  pre-check cannot count against the live schema (a foreign key whose parent table this same plan
  creates or renames) also stays `nothing`, and the database checks it when the migration runs.
- `columns` — the catalog's columns of a composite `UniqueConstraint` (`:add_composite_unique`);
  empty otherwise.
- `references` — `(table, column)` of the parent a foreign key points at (`:add_foreign_key`), or
  `nothing`.
- `condition` — the SQL condition of a `CheckConstraint` (`:add_check`), the `WHERE` of a partial
  `UniqueConstraint` (`:add_composite_unique`, #934), or `nothing`.
- `handled` — `:pre` when the operator marked the finding `handled=pre` in the plan's header (#897):
  a `Data (pre):` step of the same plan fixes the rows, so `migrate` still counts them but does not
  refuse the plan for them, and the database checks the change when the migration runs. `nothing`
  otherwise — `makemigrations` never writes it.
"""
struct LossyAlter
  kind::Symbol
  table::String
  column::String
  old_type::String
  new_type::String
  bound::Union{Nothing, Int}
  scale::Union{Nothing, Int}
  rows::Union{Nothing, Int}
  # #830: what a constraint finding needs beyond one column. A `Tuple`, not a `Vector`, so two equal
  # findings compare `==` (an immutable struct's default `==` is `===`, and a `Vector` field is
  # compared by identity).
  columns::Tuple{Vararg{String}}
  references::Union{Nothing, Tuple{String, String}}
  condition::Union{Nothing, String}
  handled::Union{Nothing, Symbol}
end

LossyAlter(kind::Symbol, table::AbstractString, column::AbstractString, old_type::AbstractString,
           new_type::AbstractString, bound, scale, rows) =
  LossyAlter(kind, String(table), String(column), String(old_type), String(new_type), bound, scale, rows,
             (), nothing, nothing, nothing)

LossyAlter(kind::Symbol, table::AbstractString, column::AbstractString, old_type::AbstractString,
           new_type::AbstractString; bound::Union{Nothing, Integer} = nothing,
           scale::Union{Nothing, Integer} = nothing, rows::Union{Nothing, Integer} = nothing,
           columns = (), references::Union{Nothing, Tuple{AbstractString, AbstractString}} = nothing,
           condition::Union{Nothing, AbstractString} = nothing, handled::Union{Nothing, Symbol} = nothing) =
  LossyAlter(kind, String(table), String(column), String(old_type), String(new_type),
             bound === nothing ? nothing : Int(bound), scale === nothing ? nothing : Int(scale),
             rows === nothing ? nothing : Int(rows), Tuple(String(c) for c in columns),
             references === nothing ? nothing : (String(references[1]), String(references[2])),
             condition === nothing ? nothing : String(condition), handled)

# The same finding with its rows counted (`nothing`: it could not be).
_with_rows(f::LossyAlter, rows::Union{Nothing, Int})::LossyAlter =
  LossyAlter(f.kind, f.table, f.column, f.old_type, f.new_type, f.bound, f.scale, rows,
             f.columns, f.references, f.condition, f.handled)

"""
    LOSSY_ALTER_KINDS

Every kind a [`LossyAlter`](@ref) can carry, with its class — the closed set, in one place:

| kind | engine | class | when |
|:-----|:-------|:------|:-----|
| `:set_not_null` | every engine | `:rows` | a nullable column becomes NOT NULL |
| `:varchar_length` | PostgreSQL, MySQL | `:rows` | a column becomes a VARCHAR shorter than it could hold |
| `:integer_range` | PostgreSQL, MySQL | `:rows` | an integer narrows, or a float/decimal becomes an integer |
| `:decimal_precision` | PostgreSQL, MySQL | `:rows` | a NUMERIC loses whole digits (or rounds up into one) |
| `:non_negative_check` | every engine | `:rows` | a `>= 0` CHECK is added (e.g. `PositiveIntegerField`) |
| `:byte_length_check` | every engine | `:rows` | a `BinaryField` byte bound is added or lowered |
| `:add_not_null` | every engine | `:rows` | a new NOT NULL column with no default is added to a table with rows |
| `:add_unique` | every engine | `:rows` | `unique = true` is added to a column holding duplicates |
| `:add_primary_key` | every engine | `:rows` | `primary_key = true` moves to a column holding duplicates (or NULLs, on PostgreSQL and MySQL) |
| `:add_composite_unique` | every engine | `:rows` | a `UniqueConstraint` is added over columns holding duplicate tuples |
| `:add_check` | every engine | `:rows` | a `CheckConstraint` is added that some rows fail |
| `:add_foreign_key` | every engine | `:rows` | a foreign key is added or re-pointed over rows with no parent |
| `:decimal_scale` | PostgreSQL, MySQL | `:silent` | a NUMERIC scale is lowered, so values round |
| `:to_integer` | PostgreSQL, MySQL | `:silent` | a float/decimal becomes an integer, so values round |
| `:to_date` | PostgreSQL, MySQL | `:silent` | a timestamp becomes a date, dropping the time |
| `:to_time` | PostgreSQL, MySQL | `:silent` | a timestamp becomes a time, dropping the date |
| `:drop_timezone` | PostgreSQL | `:silent` | `timestamptz` becomes `timestamp`, dropping the offset |
| `:text_affinity` | SQLite | `:silent` | text becomes a numeric/boolean column, so `'0042'` stores as `42` |
| `:text_cast` | PostgreSQL, MySQL | `:rows` | text becomes a number, boolean, date, timestamp, UUID, JSON, an IP address or network, or an array (the plan casts with `USING`) — or an array's element type changes other than by widening (it converts through text) — and some values do not parse |
| `:key_text` | SQLite | `:rows` | the number column of a key with no constraint becomes text, and rows that join now as numbers (7 and `"007"`) would stop joining |
| `:host_bits` | PostgreSQL | `:rows` | an IP address (`inet`) becomes a network (`cidr`), and some values have bits set right of their mask (`10.0.0.1/24`) |
| `:to_boolean` | PostgreSQL, MySQL | `:silent` | a number becomes a boolean (`USING "c" <> 0`), so every non-zero value becomes `true` |
| `:drop_default` | PostgreSQL, MySQL | `:silent` | a `USING` retype (on MySQL, any retype) must drop a database default the model does not declare, and nothing puts it back |
| `:no_implicit_cast` | PostgreSQL, MySQL | `:refused` | the engine has no automatic cast between the two types and the plan writes no `USING` — since #28, an array becoming a scalar other than text, or a scalar other than text becoming an array; on MySQL, a pair PostgreSQL has no cast for that MySQL converts by a rule changing every value (a date into a time or a number, a time into a date, a number into a date or a UUID, a boolean into JSON) or only as text (binary, JSON, a UUID) |

`:rows` findings are counted before `migrate` runs and refuse the plan when any row would fail;
`:silent` ones need `destructive = true`; `:refused` ones cannot be applied as planned.

Since #828 every pair `:no_implicit_cast` used to name gets a `USING` (see
`Dialect._postgres_retype_using`), so the planner no longer records it: text into a parsed type is
`:text_cast`, a number into a boolean `:to_boolean`, and a boolean into a number nothing at all — `true`
is 1 and `false` 0. The kind stays, for a plan written before #828, whose SQL has no `USING` and
which is still refused — and #28 gives it live pairs again: an `ArrayField` and a scalar column other
than text have no conversion PormG would write.
"""
const LOSSY_ALTER_KINDS = (
  set_not_null       = :rows,
  varchar_length     = :rows,
  integer_range      = :rows,
  decimal_precision  = :rows,
  non_negative_check = :rows,
  byte_length_check  = :rows,
  add_not_null       = :rows,
  add_unique         = :rows,
  add_primary_key    = :rows,
  add_composite_unique = :rows,
  add_check          = :rows,
  add_foreign_key    = :rows,
  decimal_scale      = :silent,
  text_cast          = :rows,
  host_bits          = :rows,
  key_text           = :rows,
  to_integer         = :silent,
  to_boolean         = :silent,
  drop_default       = :silent,
  to_date            = :silent,
  to_time            = :silent,
  drop_timezone      = :silent,
  text_affinity      = :silent,
  no_implicit_cast   = :refused,
)

"""The class of a lossy-ALTER finding — `:rows`, `:silent` or `:refused` (see [`LOSSY_ALTER_KINDS`](@ref))."""
lossy_alter_class(f::LossyAlter)::Symbol = LOSSY_ALTER_KINDS[f.kind]

# One line per finding, shared by the `makemigrations` warning, `DryRunResult`'s display and both
# error types, so the four cannot describe one finding four ways. The names are `repr`'d: they come
# from the live catalog, and a newline in one must not start a fresh line of output.
function _lossy_alter_summary(f::LossyAlter)::String
  # An added column has no old type (#829): the header writes `old=` empty.
  what = f.old_type == f.new_type ? "" :
         isempty(f.old_type) ? " ($(f.new_type))" : " ($(f.old_type) → $(f.new_type))"
  # #897: a handled finding's rows are the `Data (pre)` step's to fix, not a failure.
  rows = f.rows === nothing ? "" :
         f.handled === :pre ? " — $(f.rows) row(s) for a `Data (pre)` step to fix (handled=pre)" :
         " — $(f.rows) row(s) would fail"
  over = isempty(f.columns) ? "" : " over ($(join(repr.(f.columns), ", ")))"
  ref = f.references === nothing ? "" : " → $(repr(f.references[1])).$(repr(f.references[2]))"
  return "$(repr(f.table)).$(repr(f.column)): $(f.kind)$what$over$ref$rows"
end

const _IntType = Union{CInt16, CInt32, CInt64}
const _TextType = Union{CText, CVarChar}
const _NumericType = Union{CInt16, CInt32, CInt64, CFloat64, CDecimal}

_int_bits(::CInt16)::Int = 16
_int_bits(::CInt32)::Int = 32
_int_bits(::CInt64)::Int = 64

# Decimal digits an integer width ALWAYS holds (every 4-digit number fits a smallint, not every
# 5-digit one) and the digits it CAN reach — the two sides of a precision comparison.
_int_safe_digits(::CInt16)::Int = 4
_int_safe_digits(::CInt32)::Int = 9
_int_safe_digits(::CInt64)::Int = 18
_int_max_digits(::CInt16)::Int = 5
_int_max_digits(::CInt32)::Int = 10
_int_max_digits(::CInt64)::Int = 19

# A NUMERIC's scale: `numeric(p)` is scale 0 on PostgreSQL, and a bare `numeric` has none at all.
_decimal_scale(t::CDecimal)::Union{Int, Nothing} =
  t.precision === nothing ? nothing : something(t.scale, 0)

# Whole (pre-point) digits a type can hold, or `nothing` for unbounded — a bare `numeric` or a float.
_whole_digits(t::CDecimal)::Union{Int, Nothing} =
  t.precision === nothing ? nothing : t.precision - something(t.scale, 0)
_whole_digits(t::_IntType)::Union{Int, Nothing} = _int_max_digits(t)
_whole_digits(::CFloat64)::Nothing = nothing

# Fractional digits a type can hold: an integer none, a float or a bare `numeric` unbounded.
_frac_digits(t::CDecimal)::Union{Int, Nothing} = _decimal_scale(t)
_frac_digits(::_IntType)::Int = 0
_frac_digits(::CFloat64)::Nothing = nothing

# Does `a` hold more than `b`? `nothing` is unbounded.
_exceeds(a::Union{Int, Nothing}, b::Int)::Bool = a === nothing || a > b

# The pairs PostgreSQL cannot convert on `ALTER COLUMN … TYPE` without a `USING` clause. A DENY-list
# on purpose: listing a pair that actually converts would refuse a valid migration with no way round
# it, while a pair missing from it fails inside the transaction and rolls back — which is what every
# such plan did before this list existed. New types the renderer has always cast (`TIME`,
# `INTERVAL`, `bytea` all get a `USING`) are therefore absent.
#
# Since #828 the renderer writes a `USING` for every pair listed here too, so a castless pair is
# refused only when `_pg_retype_has_using` says otherwise — today, never. The list stays the
# definition of "castless": it is what decides that a pair NEEDS the `USING` and the row count.
# Not the only pairs with a `USING`, though: `inet` → text (#28) and `inet` → `cidr` (#905) have an
# assignment cast that would change values, so they get one anyway and are not castless.
function _pg_no_implicit_cast(old::CanonicalType, new::CanonicalType)::Bool
  # #28, first because it is decided by the array side alone: an array converts to text (an I/O cast,
  # which is an assignment cast) and to an array whose elements only widen; to anything else it has no
  # cast at all. Text has no cast to an array either, and no other scalar has one. Only the text and
  # array pairs get a `USING`, so the rest are refused.
  if old isa CArray
    new isa _TextType && return false
    new isa CArray && return !Dialect._pg_array_element_widens(old.element, new.element)
    return true
  end
  new isa CArray && return true
  # #1021: nothing has an assignment cast to `tsvector`, and none is written. `CAST(col AS tsvector)`
  # would parse the text as a tsvector LITERAL (`'grand prix'` is one lexeme), not run `to_tsvector`,
  # so it would store a wrong document without an error — the retype is refused instead. Out of
  # `tsvector`, only text has a cast (an I/O one).
  new isa CTsVector && return true
  old isa CTsVector && return !(new isa _TextType)
  old isa _TextType && return new isa Union{_NumericType, CBool, CDate, CDateTime, CUUID, CJSON, CInet, CCidr}
  old isa CBool && return new isa _NumericType
  # #2081: a number is no date and no UUID. A key whose table was made before its column took the referenced type reaches these.
  old isa _NumericType && return new isa Union{CBool, CDate, CDateTime, CUUID}
  return false
end

# Does the plan carry a `USING` for this pair? Asked of the renderer itself, so the ALTER it writes and
# the finding recorded here cannot disagree (#828). The column name and type text do not affect the
# answer.
_pg_retype_has_using(old::CanonicalType, new::CanonicalType)::Bool =
  Dialect._postgres_retype_using("c", old, new, "t") !== nothing

"""
    _lossy_alters(delta, conn; table, column) -> Vector{LossyAlter}

The lossy-ALTER findings for one column change, read from its `ColumnDelta` alone (#803). `table`
and `column` are the catalog's names before the plan runs. One change can yield two findings: a
float becoming an integer both rounds (`:to_integer`) and can overflow (`:integer_range`). A side
the compiler could not read (`CUnsupported`, or a degraded spec) is never classified — PormG cannot
say what it holds.
"""
function _lossy_alters(delta::ColumnDelta, conn::_SQLEngine;
                       table::AbstractString, column::AbstractString)::Vector{LossyAlter}
  old_spec, new_spec = delta.old_spec, delta.new_spec
  finding(kind; kw...) = LossyAlter(kind, table, column, old_spec.raw, new_spec.raw; kw...)
  readable = !(old_spec.type isa CUnsupported) && !(new_spec.type isa CUnsupported)
  type_found = (:type in delta && readable) ?
    _lossy_type_alters(old_spec.type, new_spec.type, conn, finding) : LossyAlter[]
  # An ALTER that cannot run at all makes every other finding on the column moot — and a CHECK
  # finding beside it would be counted against a column of the OLD type (`"c" < 0` on a varchar),
  # which PostgreSQL rejects as a query rather than answering.
  any(f -> f.kind === :no_implicit_cast, type_found) && return type_found
  # #828: the same reason, one step weaker. Across a castless pair the column holds the OLD type
  # until the `USING` runs, so a CHECK count (`"c" < 0`) would compare text or a boolean with a
  # number, which PostgreSQL rejects as a query. The nullability and uniqueness findings below read
  # no value and stay; the CHECK one is left to the database, which still enforces it.
  castless = :type in delta && readable && _no_implicit_cast(conn, old_spec.type, new_spec.type)
  # #828: `alter_field` drops the old default before a `USING` retype (PostgreSQL would cast it, and
  # cannot) and sets the DECLARED one after. A live expression default the model does not declare is
  # never part of the delta (`_defaults_equal`), so nothing would set it back: the retype would remove
  # it silently. That is a change to how future rows are written, so it takes the opt-in — or the
  # model declares it as a `db_default`, and it is restored.
  #
  # Asked of `_pg_retype_has_using` alone, not of `castless`: `inet` → text has an assignment cast
  # and still gets a `USING` (`abbrev`, #28), and `alter_field` drops the default before ANY `USING`.
  # On MySQL every retype drops it (`_retype_drops_default`), since the MODIFY restates the column.
  if :type in delta && readable &&
     _retype_drops_default(conn, old_spec.type, new_spec.type) &&
     old_spec.default isa ExpressionDefault && new_spec.default isa NoDefault
    push!(type_found, finding(:drop_default))
  end

  found = LossyAlter[]
  if :nullable in delta && old_spec.nullable && !new_spec.nullable
    push!(found, finding(:set_not_null))
  end
  if :checks in delta && !castless
    if any(c -> c isa NonNegativeCheck, new_spec.checks) && !any(c -> c isa NonNegativeCheck, old_spec.checks)
      push!(found, finding(:non_negative_check))
    end
    new_bound = [c.max_bytes for c in new_spec.checks if c isa ByteLengthCheck]
    old_bound = [c.max_bytes for c in old_spec.checks if c isa ByteLengthCheck]
    if !isempty(new_bound) && (isempty(old_bound) || minimum(old_bound) > minimum(new_bound)) &&
       _byte_length_countable(old_spec.type, conn)
      push!(found, finding(:byte_length_check; bound = minimum(new_bound)))
    end
  end
  # #830: a constraint the rows must already satisfy. A primary key is unique too, so a column that
  # becomes the key is one finding, not two.
  if :primary_key in delta && new_spec.primary_key && !old_spec.primary_key
    push!(found, finding(:add_primary_key))
  elseif :unique in delta && new_spec.unique && !old_spec.unique && !new_spec.primary_key
    push!(found, finding(:add_unique))
  end
  append!(found, type_found)
  return found
end

"""
    _lossy_foreign_key(delta, conn; table, column, field = nothing) -> Vector{LossyAlter}

The `:add_foreign_key` finding for a column change that adds or re-points a foreign key (#830): rows
whose value has no parent row fail the constraint. `table` and `column` are the catalog's names.
None when the parent's physical table is unknown, or when the same change retypes the column — the
count would compare the child's OLD type against the parent key, which PostgreSQL may reject as a
query; the database still checks such a key when the migration runs. The exception is SQLite's number
column that becomes text (#2081), counted as the text it will hold. For a `field` with no constraint
(`db_constraint = false`) the finding is `:key_text`: the rows that join now as numbers and would stop joining.
"""
function _lossy_foreign_key(delta::ColumnDelta, conn::_SQLEngine; table::AbstractString, column::AbstractString, field = nothing)::Vector{LossyAlter}
  ref, old_ref = delta.new_spec.reference, delta.old_spec.reference
  # #2081: an INTEGER key column that becomes text keeps the numbers SQLite made of the text it was given: 7 for "007", which
  # no parent holds. Those rows are counted, and the plan is refused, instead of failing the rebuild's own key check.
  if :type in delta && _key_text_was_numbered(conn, delta.old_spec.type, delta.new_spec.type)
    parent = ref === nothing && field isa Models.sRelationalColumn ? _key_reference(field) : ref
    (parent === nothing || parent.table === nothing) && return LossyAlter[]
    return [LossyAlter(ref === nothing ? :key_text : :add_foreign_key, table, column, delta.old_spec.raw, delta.new_spec.raw; references = (parent.table, parent.column))]
  end
  (ref === nothing || ref.table === nothing || :type in delta) && return LossyAlter[]
  # The same decision `_fk_constraint_action` makes: a new key, or one whose target moved.
  (old_ref === nothing || !isempty(reference_delta(ref, old_ref))) || return LossyAlter[]
  return [LossyAlter(:add_foreign_key, table, column, delta.old_spec.raw, delta.new_spec.raw;
                     references = (ref.table, ref.column))]
end

"""
    _lossy_composite_unique(table, name, columns; condition = nothing) -> Vector{LossyAlter}

The `:add_composite_unique` finding for a `UniqueConstraint` the plan creates on an existing table
(#830). `columns` are the catalog's names for its members, or `nothing` for a member the catalog
does not have yet (a column this plan adds): that one cannot be counted, so there is no finding.
`condition` is a partial constraint's `WHERE` (#934): only the rows it matches are counted, and like
a CHECK's condition it is interpolated only once the models file vouches for it
(`_anchor_check_conditions`).
"""
function _lossy_composite_unique(table::AbstractString, name::AbstractString, columns::AbstractVector;
                                 condition::Union{AbstractString, Nothing} = nothing)::Vector{LossyAlter}
  any(c -> c === nothing, columns) && return LossyAlter[]
  return [LossyAlter(:add_composite_unique, table, name, "", ""; columns = String[c for c in columns],
                     condition = condition === nothing ? nothing : String(condition))]
end

"""
    _lossy_check(table, check, countable) -> Vector{LossyAlter}

The `:add_check` finding for a `CheckConstraint` the plan adds to an existing table (#830): the rows
whose condition is false fail it. `countable` is the planner's answer to whether every column the
condition names exists in the catalog with its current type — a condition over a column this plan
adds or retypes cannot be evaluated before the plan runs, so it is not a finding.
"""
_lossy_check(table::AbstractString, c::Models.CheckConstraint, countable::Bool)::Vector{LossyAlter} =
  countable ? [LossyAlter(:add_check, table, c.name, "", ""; condition = c.condition)] : LossyAlter[]

"""
    _lossy_add_column(spec, conn; table, temporary_default) -> Vector{LossyAlter}

The finding for a column the plan ADDS (#829), which has no `ColumnDelta` and so never reaches
`_lossy_alters`. A NOT NULL column with no default has nothing to put in the rows already there:
PostgreSQL's `ADD COLUMN` fails on the first one, and SQLite's (routed through the table rebuild,
see `Dialect.sqlite_add_column_defers_not_null`) fails on the copy. An empty table takes it on both.

Not a finding: a nullable column; one with a `default` or `db_default` (both fill existing rows); one
the planner gives a temporary default (`_get_temporary_default_value`, #607); and an identity, which
the engine fills itself. `spec` is the declared column's; `table` is the catalog's name for the table.
"""
function _lossy_add_column(spec::ColumnSpec, ::_SQLEngine;
                           table::AbstractString, temporary_default::Any = nothing)::Vector{LossyAlter}
  (spec.nullable || !(spec.default isa NoDefault) || temporary_default !== nothing ||
   spec.identity !== nothing) && return LossyAlter[]
  # A spec the compiler could not read (the #69 fail-safe's `CUnsupported`) says nothing reliable
  # about its default — `_degraded_spec` writes `NoDefault()` when the default would not compile — so
  # it is not classified, as `_lossy_alters` skips an unreadable side.
  spec.type isa CUnsupported && return LossyAlter[]
  return [LossyAlter(:add_not_null, table, spec.name, "", spec.raw)]
end

# The byte-bound pre-check measures the column as it is NOW. SQLite's `length(CAST(… AS BLOB))`
# measures any value; PostgreSQL's `octet_length` exists for `bytea` and the string types only, so a
# column of another type moving to a bounded `BinaryField` gets no count (and no finding: the
# engine, not a stale type, decides that ALTER).
_byte_length_countable(old::CanonicalType, ::PormGPostgres)::Bool = old isa Union{CBytes, _TextType}
_byte_length_countable(::CanonicalType, ::PormGSQLite)::Bool = true
_byte_length_countable(::CanonicalType, ::PormGMySQL)::Bool = true   # `LENGTH` measures any value

function _lossy_type_alters(old::CanonicalType, new::CanonicalType, ::PormGSQLite, finding)::Vector{LossyAlter}
  # SQLite enforces no length, width, precision or scale, so the only type change that alters a
  # stored value is text moving under a numeric affinity.
  (old isa _TextType && new isa Union{_NumericType, CBool}) ? [finding(:text_affinity)] : LossyAlter[]
end

function _lossy_type_alters(old::CanonicalType, new::CanonicalType, conn::PormGPostgres, finding)::Vector{LossyAlter}
  if _pg_no_implicit_cast(old, new)
    # The ALTER cannot run at all, so nothing narrower is worth reporting beside it.
    _pg_retype_has_using(old, new) || return [finding(:no_implicit_cast)]
    # #828: it runs through the `USING`. Text is parsed by the target type, so a value that does not
    # parse (or overflows it) fails the ALTER — one count covers both. A number into a boolean
    # applies and changes values; a boolean into a number loses nothing.
    old isa _TextType && return [finding(:text_cast)]
    # #28: an array whose elements change converts through text (see `_postgres_retype_using`): an
    # element the new type does not parse fails the ALTER, so the rows are counted like text's. The
    # element changes that apply WITHOUT failing — a scale that rounds, an offset or a time of day
    # dropped — are the scalar ones, and need the same opt-in.
    if old isa CArray && new isa CArray
      silent = filter(f -> f.kind in (:decimal_scale, :to_date, :to_time, :drop_timezone),
                      _lossy_type_alters(old.element, new.element, conn, finding))
      return [finding(:text_cast); silent]
    end
    new isa CBool && return [finding(:to_boolean)]
    return LossyAlter[]
  end
  found = LossyAlter[]
  # #905: an address with bits right of its mask is not a network. The plan converts through text
  # (`Dialect._postgres_retype_using`), so such a row fails the ALTER instead of having those bits
  # zeroed by the assignment cast; a host (`/32`, `/128`) converts unchanged. `cidr` → `inet` loses
  # nothing.
  old isa CInet && new isa CCidr && push!(found, finding(:host_bits))
  if new isa CVarChar && new.length !== nothing
    # Any old type converts to a string through its text form, so any of them can be too long.
    (old isa CVarChar && old.length !== nothing && old.length <= new.length) ||
      push!(found, finding(:varchar_length; bound = new.length))
  end
  if new isa _IntType
    if old isa Union{CFloat64, CDecimal} && _exceeds(_frac_digits(old), 0)
      push!(found, finding(:to_integer))
    end
    too_wide = old isa _IntType ? _int_bits(old) > _int_bits(new) :
               old isa Union{CFloat64, CDecimal} ? _exceeds(_whole_digits(old), _int_safe_digits(new)) : false
    too_wide && push!(found, finding(:integer_range; bound = _int_bits(new)))
  end
  if new isa CDecimal && new.precision !== nothing && old isa _NumericType
    new_whole, new_scale = _whole_digits(new), _decimal_scale(new)
    old_whole, old_frac = _whole_digits(old), _frac_digits(old)
    # Equal whole digits still fail when the scale shrinks: `9.999` rounds UP to `10.00`, which a
    # `numeric(3,2)` cannot hold.
    fewer_whole = _exceeds(old_whole, new_whole)
    carry = old_whole == new_whole && _exceeds(old_frac, new_scale)
    (fewer_whole || carry) && push!(found, finding(:decimal_precision; bound = new_whole, scale = new_scale))
    _exceeds(old_frac, new_scale) && push!(found, finding(:decimal_scale; scale = new_scale))
  end
  if old isa CDateTime
    new isa CDate && push!(found, finding(:to_date))
    new isa CTime && push!(found, finding(:to_time))
    new isa CDateTime && old.with_timezone && !new.with_timezone && push!(found, finding(:drop_timezone))
  end
  return found
end

# The MySQL retypes refused as castless (measured on 8.4): pairs PostgreSQL has no cast for, which MySQL
# converts by a rule that gives every value another meaning — a DATE into a TIME is midnight, a TIME into a
# DATE or DATETIME takes today's date, a date into a number is its digits (`20240506`), a number into a date
# is read back from such digits, a number into a UUID's `CHAR(36)` is text no UUID reads, a boolean into JSON
# is `1`, a value into binary is its text's bytes — or fails part-way through the plan on rows nothing
# counted (a date into JSON; binary, JSON and a UUID convert only to and from text). Text into any of them
# is counted instead (`:text_cast`), and a number into JSON keeps the number.
function _mysql_no_implicit_cast(old::CanonicalType, new::CanonicalType)::Bool
  temporal, scalar = Union{CDate, CTime, CDateTime}, Union{_NumericType, CBool}
  old isa temporal && new isa Union{scalar, CJSON} && return true
  old isa scalar && new isa temporal && return true
  old isa CDate && new isa CTime && return true
  old isa CTime && new isa Union{CDate, CDateTime} && return true
  old isa CBool && new isa CJSON && return true                     # `1`, not `true`
  old isa CBytes && new isa CBytes && return false
  (old isa CBytes || new isa CBytes) && return !(old isa _TextType || new isa _TextType)
  old isa Union{CJSON, CUUID} && return !(new isa _TextType)
  new isa CUUID && return !(old isa _TextType)
  return false
end

# MySQL (#1130 phase 4b): `MODIFY COLUMN` converts every other pair, and under the strict `sql_mode` PormG
# pins a row that does not convert or fit fails the ALTER instead of being cut or clipped — so those
# changes are counted (`:rows`), measured on 8.4 for each kind below:
#   * a string too long for the new length (1265/1406) — trailing spaces included, unlike PostgreSQL;
#   * an integer out of the new range (1264), a `TINYINT(1)` (a boolean) included;
#   * a decimal with too many whole digits (1264);
#   * text that is not a number, a date, a time, JSON or a UUID (1366, 1292, 3140; a UUID column is a
#     `CHAR(36)`, which takes any text, so PormG counts the values that are not UUIDs).
# What MySQL applies and changes — a fraction rounded off (a lower scale, a number into an integer), a
# timestamp's time of day or date dropped, a number into a boolean — is reported as on PostgreSQL.
function _lossy_type_alters(old::CanonicalType, new::CanonicalType, conn::PormGMySQL, finding)::Vector{LossyAlter}
  _mysql_no_implicit_cast(old, new) && return [finding(:no_implicit_cast)]
  found = LossyAlter[]
  if old isa _TextType && new isa Union{_NumericType, CBool, CDate, CTime, CDateTime, CJSON, CUUID}
    push!(found, finding(:text_cast))
    return found
  end
  if new isa CVarChar && new.length !== nothing
    (old isa CVarChar && old.length !== nothing && old.length <= new.length) ||
      push!(found, finding(:varchar_length; bound = new.length))
  end
  if new isa _IntType
    if old isa Union{CFloat64, CDecimal} && _exceeds(_frac_digits(old), 0)
      push!(found, finding(:to_integer))
    end
    too_wide = old isa _IntType ? _int_bits(old) > _int_bits(new) :
               old isa Union{CFloat64, CDecimal} ? _exceeds(_whole_digits(old), _int_safe_digits(new)) : false
    too_wide && push!(found, finding(:integer_range; bound = _int_bits(new)))
  end
  if new isa CBool && old isa Union{_IntType, CFloat64, CDecimal}
    push!(found, finding(:integer_range; bound = 8))   # a TINYINT holds -128..127
    push!(found, finding(:to_boolean))
  end
  if new isa CDecimal && new.precision !== nothing && old isa _NumericType
    new_whole, new_scale = _whole_digits(new), _decimal_scale(new)
    old_whole, old_frac = _whole_digits(old), _frac_digits(old)
    fewer_whole = _exceeds(old_whole, new_whole)
    carry = old_whole == new_whole && _exceeds(old_frac, new_scale)
    (fewer_whole || carry) && push!(found, finding(:decimal_precision; bound = new_whole, scale = new_scale))
    _exceeds(old_frac, new_scale) && push!(found, finding(:decimal_scale; scale = new_scale))
  end
  if old isa CDateTime
    new isa CDate && push!(found, finding(:to_date))
    new isa CTime && push!(found, finding(:to_time))
  end
  return found
end

# ── inspectdb's compiler: ColumnSpec → PormGField ──────────────────────────────────────────────

# Dispatch-only engines for the one reader that has no connection in hand — the PostgreSQL row
# decoder, which is handed a row of the schema dump and asked for a model. `field_from_spec` chooses structs
# per ENGINE (a `CInt64` is always a `BigIntegerField` on PostgreSQL, and on SQLite the declared word decides:
# `_declares_bigint`) and never touches a connection, so a subtype with no
# fields is enough. The same shape every planner unit test uses for its mock connections.
struct _PostgresEngine <: PormGPostgres end
struct _SQLiteEngine <: PormGSQLite end

"""
    _inspectdb_key_arm(spec::ColumnSpec) -> Symbol

Which of the readers' four key arms a column lands on — `:uuid_pk`, `:reference`, `:varchar_pk`,
`:id_pk` — or `:generic` for a column that is none of them. The order is the contract both readers
have kept in lockstep since #409 (uuid key, then relation, then sized textual key, then the
`IDField` fallback), stated ONCE so [`field_from_spec`](@ref), the SQLite identity rule in the
reader and `Migrations.check` cannot drift apart on it — `check` used to mirror this selection with
a private copy per engine, and said in its own comment that it could therefore drift.
"""
_inspectdb_key_arm(spec::ColumnSpec)::Symbol = _key_arm(spec.primary_key, spec.type, spec.reference !== nothing)

# The same rule over the raw facts, for the readers — which need the arm BEFORE the spec exists,
# because the arm decides how the column's default is read and whether it carries the SQLite identity.
function _key_arm(primary_key::Bool, ctype::CanonicalType, has_reference::Bool)::Symbol
  primary_key && ctype isa CUUID && return :uuid_pk
  has_reference && return :reference
  primary_key && ctype isa CVarChar && ctype.length !== nothing && return :varchar_pk
  primary_key && return :id_pk
  return :generic
end

# The bare-`IDField` key, precisely: the fall-through key arm on an INTEGER column. It is the one arm
# that never reads a default (its slot is `Union{Int64, Nothing}`, and a legacy `serial` key's
# `nextval(…)` could not be declared there) and, on SQLite, the one that compiles the identity. A
# TEXT or REAL key also lands on `:id_pk` — PormG can declare a lengthless textual key only as
# `UUIDField(primary_key = true)`, which renders bare `TEXT` on SQLite — and must take neither, or a
# `UUIDField` key would rebuild its table on every run (found in review; the retired reader had the
# same defect, flattening every such key to an `IDField`).
_integer_key_arm(arm::Symbol, ctype::CanonicalType)::Bool =
  arm === :id_pk && ctype isa Union{CInt16, CInt32, CInt64}

"""
    _arm_carries_db_default(arm, ctype, conn) -> Bool

Whether the field [`field_from_spec`](@ref) builds for this arm has a `db_default` slot to put an
expression default into (#496).

**Asked by both sides, so `Migrations.check` and the importer cannot disagree** — `check`'s
`_expression_default_finding` decides whether to report a column with it, and `field_from_spec`
gates the slot it passes on it. That second call is what makes this a shared rule rather than a
mirror of the if/else below; a mirror is the `_pg_key_arm_ignores_default` shape #522 deleted for
drifting, and the same reason [`_key_arm`](@ref) is stated once.

The arms that do NOT carry it are exactly the ones that compile to an `sIDField`, and `sIDField` has
no slot on purpose: PostgreSQL rejects a column that is both `GENERATED … AS IDENTITY` and carries a
`DEFAULT`, so giving it one would make invalid DDL declarable.

That is broader than `_integer_key_arm`, and the gap it closes was a live defect: a `BLOB PRIMARY
KEY DEFAULT (randomblob(16))` lands on `:id_pk`, compiles to `IDField` on the `else` branch below
— discarding the expression — yet `check` still reported it and told the user to *"declare it as
`db_default=`"*. `IDField` does not accept the keyword, so following that advice produced an
"Unexpected parameter … will be ignored" warning and changed nothing. Found in review.

The one `:id_pk` arm that DOES carry it is a lengthless `TEXT` key on SQLite, which
`_inspectdb_field` compiles to `UUIDField(primary_key = true)` — the single lengthless textual key
PormG can declare.
"""
_arm_carries_db_default(arm::Symbol, ctype::CanonicalType,
                        conn::_SQLEngine)::Bool =
  arm !== :id_pk || (_text_key_is_uuid(conn) && ctype isa CText)

# The inverse of `Models._foreign_key_on_delete_sql` for the values a catalog can hold: the stored
# clause back to the spelling a models file declares. `NO ACTION` is `nothing` — lossless, because
# `nothing` and `DO_NOTHING` both render it (#292, `_pg_confdeltype_to_on_delete`) — and `RESTRICT`
# is what a declared `PROTECT` comes back as, one way, as documented on the render function.
function _on_delete_from_clause(clause::Union{String, Nothing})::Union{String, Nothing}
  clause === nothing && return nothing
  action = uppercase(strip(clause))
  (isempty(action) || action == "NO ACTION") && return nothing
  return replace(action, " " => "_")
end

"""
    field_from_spec(spec::ColumnSpec, table::LiveTable, conn) -> PormGField

`inspectdb`'s compiler (#522): the field a models file should DECLARE for a live column, chosen so
that `column_spec(field_from_spec(spec, table, conn), conn) == spec` wherever a declaration can say
what the column is. This is the one place a struct is picked from a `ColumnSpec`, and it is
deliberately off the diff path — `makemigrations` compares specs, so a choice made here can no
longer become a schema opinion the planner acts on (#408, #409, #418 and #437 were all that shape).

The key arms and their order are [`_inspectdb_key_arm`](@ref)'s. Where the declaration vocabulary
cannot say what the column is, the choice is made here, once, and said out loud rather than made
silently:

  * a lengthless `varchar` or an unparameterised `numeric` has no declarable form — `CharField`
    always renders a length and `DecimalField` a precision — so the constructor default is emitted
    and a warning names the column; the first `makemigrations` then plans the width, visibly,
    instead of the two sides pretending to agree (the old reader fabricated `varchar(250)` and
    `numeric(10, 2)` and said nothing);
  * a type outside the closed `CanonicalType` set is emitted as `TextField` with a warning naming
    the raw type — the old reader's silent `:TextField` fallback made a declared `TextField` equal
    to an `inet` column forever (an `inet` is in the set since #28; a `macaddr` is not);
  * an integer key is `IDField` on both engines, the only integer key PormG can declare, carrying
    the catalog's identity on PostgreSQL; `PROTECT` comes back as `RESTRICT` and `DO_NOTHING` as no
    action, the folds `_foreign_key_on_delete_sql` documents.

The struct per type is per ENGINE only where the renderer is: `CInt64` is `BigIntegerField` on
PostgreSQL (`bigint`), while on SQLite, where both fields write `INTEGER`, the column's declared word
decides: `BIGINT` or `INT8` is `BigIntegerField`, `INTEGER` or `INT` is `IntegerField` unless the
default needs more than 32 bits. The word is read from `spec.raw` for this choice alone; the
canonical type is one, so the diff never sees it. `CDateTime(false)` is `DateTimeField(type = "TIMESTAMP")` on
PostgreSQL and the default flavour on SQLite, which has no other. On the uuid-key, sized-textual-key
and generic arms `unique` and `db_index` are the COMPUTED facts, never a literal `true` — the rule
every key arm of the old readers had to re-learn (#334): a literal that disagrees with the struct's
own constructor default manufactures a permanent disagreement with a plain declaration. The
`IDField` arm and a pk-fk `OneToOneField` pass the literals their constructors default to (`unique =
true`, `db_index = true`), which is the same rule from the other side.

A default the constructor refuses degrades through `_field_or_drop_default`, with the same warning
the readers have always emitted — the readers coerce every literal per `CanonicalType` first, so
this is a second line of defence, not the policy.
"""
function field_from_spec(spec::ColumnSpec, table::LiveTable,
                         conn::_SQLEngine)::PormGField
  # MySQL (#1130 phase 4c): an expression default PormG stamped is read by its marker without the
  # declaration validator, and its text has no declarable form when MySQL's re-print cannot be rewritten
  # (`_mysql_declarable_sql`: a reserved-word column, a backslash in a literal). The constructor would
  # refuse it, so it is left out of the declaration, said out loud, rather than aborting the whole import.
  # PostgreSQL's and SQLite's readers validated every expression already, so this never fires there.
  if spec.default isa ExpressionDefault && !is_valid_db_default_sql(spec.default.sql)
    @warn _DEFAULT_DROPPED_MESSAGE table = string(table.name) column = spec.name default = spec.default.sql reason = "the DEFAULT is an expression MySQL prints in a form no declaration can hold (a reserved-word column, a backslash in a literal); declare it by hand"
    spec = _with_default(spec, NoDefault())
  end
  default = spec.default isa LiteralDefault ? spec.default.value : nothing
  # #496: an expression default becomes a `db_default=` in the generated models file instead of
  # being discarded. The PIN is recorded here rather than in the reader, because `ColumnSpec` carries
  # no engine — and it does not need to: the connection that read the column IS its origin engine,
  # by construction. A portable spelling comes back as a bare `String` so a models file generated
  # from SQLite still works on PostgreSQL; anything else is pinned to the engine it was read from,
  # which is what "pinned to its origin engine" means operationally.
  # GATED on the same predicate `Migrations.check` asks, so the two are one rule rather than two
  # readings of one. The arms that answer `false` all compile to an `sIDField` below and would drop
  # the keyword anyway — `_inspectdb_field`'s `:id_pk` branches simply do not pass it — so this
  # changes no output today. What it changes is the failure mode: re-pointing one of those branches
  # at a slot-bearing field now disagrees with `check` HERE, at one line, instead of in the gap
  # between two files. The mirror it replaces is the `_pg_key_arm_ignores_default` /
  # `_sqlite_key_arm_ignores_default` shape #522 deleted for drifting; flagged in the delta review
  # before it could grow back.
  db_default = _arm_carries_db_default(_inspectdb_key_arm(spec), spec.type, conn) ?
               _db_default_from_spec(spec, conn) : nothing
  indexed = haskey(table.indexes, spec.name)
  # `db_default` sits OUTSIDE the retry closure while `default` is inside it, and the asymmetry is
  # deliberate rather than an oversight: `_field_or_drop_default` exists to rebuild the field when a
  # constructor REFUSES a literal, and a `db_default` cannot cause that. It is already canonical and
  # already passed `is_valid_db_default_sql` in `_default_or_drop`; the portable/pinned refusal
  # cannot fire because introspection always supplies a pin or a vocabulary spelling; and both
  # cannot be set at once because `_default_or_drop` returns either a literal or an expression,
  # never both.
  field = _field_or_drop_default(table.name, spec.name, default) do d
    _inspectdb_field(spec, table.name, conn, indexed, d, db_default)
  end
  spec.default isa GeneratedExpression && _inspectdb_generated!(field, spec, table.name)
  return field
end

# #1032: a live generated column. The declaration vocabulary has one generated field, a
# `SearchVectorField` built by `generated_from`/`config`/`weights`; a column PormG created that way
# carries a marker vouching for the expression's declared hash, so its keywords are recovered by a
# LOOSE read of the deparsed text, accepted only when re-rendering them hashes to what the marker
# vouches for. The hash is what makes the loose read safe: a misread renders a different text and is
# discarded. Anything else — another type, a VIRTUAL column, a hand-made expression, a stale marker —
# is written as the plain field with a warning, never silently: `_defaults_equal` lets an unowned
# generated column converge against that plain declaration, so nothing is planned against it.
function _inspectdb_generated!(field::PormGField, spec::ColumnSpec, table_name::AbstractString)::PormGField
  g = spec.default::GeneratedExpression
  if field isa Models.sSearchVectorField && g.stored && g.owned !== nothing
    recovered = _recover_generated_search_vector(g.sql, g.owned)
    if recovered !== nothing
      field.generated_from, field.config, field.weights = recovered
      return field
    end
  end
  # An OWNED column whose keywords were not recovered is the one case the plain declaration is not
  # safe for: `_defaults_equal` calls it a change, and the next plan drops its expression. Said so.
  consequence = g.owned === nothing ?
    "makemigrations leaves the column as it is." :
    "PormG created it, so against this plain declaration makemigrations plans ALTER COLUMN … DROP " *
    "EXPRESSION: declare generated_from, config and weights by hand to keep it generated."
  @warn "inspectdb: column '$(spec.name)' of table '$(table_name)' is a generated column " *
        "(GENERATED ALWAYS AS (…) $(g.stored ? "STORED" : "VIRTUAL")), and its expression could not be " *
        "written as a field declaration. It is declared as a plain field; $(consequence) (#1032)" table = table_name column = spec.name expression = g.sql
  return field
end

const _GENERATED_CONFIG_RE = r"'([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)?)'::regconfig"
const _GENERATED_SOURCE_RE = r"COALESCE\(\(*(\"?)([A-Za-z_][A-Za-z0-9_]*)\1"
const _GENERATED_WEIGHT_RE = r"'([A-D])'::\"char\""

function _recover_generated_search_vector(sql::AbstractString, owned::AbstractString)
  cfg = match(_GENERATED_CONFIG_RE, sql)
  cfg === nothing && return nothing
  columns = Tuple(String(m.captures[2]) for m in eachmatch(_GENERATED_SOURCE_RE, sql))
  (isempty(columns) || !allunique(columns)) && return nothing
  labels = Tuple(String(m.captures[1]) for m in eachmatch(_GENERATED_WEIGHT_RE, sql))
  weights = isempty(labels) ? nothing : labels
  weights === nothing || length(weights) == length(columns) || return nothing
  # PostgreSQL prints a config without its schema when the schema is on the search path, so a declared
  # `pg_catalog.english` reads back as `english`: both spellings are tried, and the hash picks.
  quoted = ["\"$(c)\"" for c in columns]
  for config in (String(cfg.captures[1]), "pg_catalog." * cfg.captures[1])
    db_default_hash(ts_generated_document_sql(quoted, config, weights)) == owned && return (columns, config, weights)
  end
  return nothing
end

# The `db_default` an introspected column declares, or `nothing`.
_db_default_from_spec(spec::ColumnSpec, conn::_SQLEngine) =
  if !(spec.default isa ExpressionDefault)
    nothing
  elseif db_default_is_portable(spec.default.sql)
    canonical_db_default(spec.default.sql)
  else
    NamedTuple{(_engine_key(conn),)}((spec.default.sql,))   # pinned to this engine
  end

# #28: the element field of an adopted array column — the bare constructor of the element's kind, as
# `parse_canonical_type` only produces a `CArray` for an element `ArrayField` can declare. The element
# keeps the constructor's `null = false`: the catalog has no per-element NOT NULL to read, and NULL
# elements are then refused on write, as for any declared `ArrayField` that does not opt in. The two
# modifier-less spellings warn exactly as their scalar arms do, for the same reason.
function _inspectdb_array_element(kind::CanonicalType, spec::ColumnSpec, table_name::AbstractString,
                                  conn::PormGPostgres)::PormGField
  kind isa CInt32 && return Models.IntegerField()
  kind isa CInt64 && return Models.BigIntegerField()
  kind isa CFloat64 && return Models.FloatField()
  kind isa CBool && return Models.BooleanField()
  kind isa CText && return Models.TextField()
  kind isa CDate && return Models.DateField()
  kind isa CUUID && return Models.UUIDField()
  kind isa CDateTime && return kind.with_timezone ? Models.DateTimeField() : Models.DateTimeField(type = "TIMESTAMP")
  if kind isa CDecimal
    (kind.precision !== nothing && kind.scale !== nothing) &&
      return Models.DecimalField(max_digits = kind.precision, decimal_places = kind.scale)
    @warn "inspectdb: the array's numeric element type carries no precision, which no DecimalField can " *
          "declare; emitting the constructor default. The first makemigrations will plan that width." table = string(table_name) column = spec.name type = spec.raw
    return Models.DecimalField()
  end
  if kind isa CVarChar
    kind.length === nothing || return Models.CharField(max_length = kind.length)
    @warn "inspectdb: the array's element is a varchar without a length, which no CharField can " *
          "declare; emitting the constructor default. The first makemigrations will plan that length." table = string(table_name) column = spec.name type = spec.raw
    return Models.CharField()
  end
  # Unreachable while `_ArrayElementKind` and this function list the same kinds.
  throw(InvalidMigrationError("inspectdb: no ArrayField element declares $(kind) (column $(spec.name) of $(table_name))"))
end

# `inspectdb`'s fall-through primary key (`:id_pk`), per engine (#1129 item 2): one method each, no
# fallback, because what a key PormG cannot otherwise name becomes is an engine fact.
function _inspectdb_id_pk(conn::PormGPostgres, arm::Symbol, ctype::CanonicalType, spec::ColumnSpec,
                          table_name::AbstractString, indexed::Bool, default, db_default)::PormGField
  # INTENTIONAL ENGINE DIVERGENCE, documented: on PostgreSQL every fall-through key stays an
  # `IDField`, because PostgreSQL renders PormG's own non-integer keys as `uuid` / `varchar(n)` —
  # which take the arms above — so a bare `text` or `numeric` key here can only be adopted, and
  # no declaration renders one. SQLite (below) maps a bare `TEXT` key to `UUIDField`, because
  # that IS what `UUIDField(primary_key = true)` renders there. Both engines say so when they
  # flatten, never silently.
  if !_integer_key_arm(arm, ctype)
    @warn "inspectdb: no PormG field declares a primary key of this type on PostgreSQL; emitting " *
          "IDField. A declared IDField will NOT match this column, so makemigrations plans a " *
          "retype unless the column is declared by hand." table = string(table_name) column = spec.name type = spec.raw
  end
  identity = spec.identity
  return Models.IDField(generated = identity !== nothing,
                        generated_always = identity !== nothing && identity.always,
                        unique = true, null = false, db_index = true)
end

function _inspectdb_id_pk(conn::PormGSQLite, arm::Symbol, ctype::CanonicalType, spec::ColumnSpec,
                          table_name::AbstractString, indexed::Bool, default, db_default)::PormGField
  if _integer_key_arm(arm, ctype)
    # #1393: a rowid alias (the reader's identity) is a key SQLite fills, `IDField()`; any other integer
    # key — a `BIGINT` or `INT` key, `WITHOUT ROWID` — is one the caller supplies, and SQLite refuses an
    # insert without it, so it is `IDField(generated = false)`, which renders such a key. (#1334 removed
    # the `auto_increment = false` this reader used to write here, which changed no column.)
    return Models.IDField(generated = spec.identity !== nothing, null = false, primary_key = true)
  elseif ctype isa CText
    # A bare `TEXT PRIMARY KEY` is what `UUIDField(primary_key = true)` renders on SQLite (the
    # reverse map writes `TEXT` for `UUID`), and it is the ONE lengthless textual key PormG can
    # declare — `TextField` does not accept `primary_key`. Computed `unique`/`db_index`, matching
    # that constructor's defaults; the retired reader flattened this key to an `IDField`, which
    # regenerated a models file that rebuilt the table (an `INSERT … SELECT` of uuids into a rowid).
    # Said out loud like every other lossy choice here: the column may hold text that is not a
    # UUID, and `UUIDField` validates every write — that is a runtime error a warning at import
    # time can prevent.
    @warn "inspectdb: a lengthless TEXT primary key is emitted as UUIDField(primary_key = true), " *
          "the one declaration that renders it on SQLite. If the key holds text that is not a " *
          "UUID, declare the column by hand." table = string(table_name) column = spec.name
    return Models.UUIDField(primary_key = true, unique = spec.unique, null = false,
                            db_index = indexed, default = default, db_default = db_default)
  else
    # A `REAL` key, say. Not a rowid alias, so SQLite does not fill it: `generated = false` (#1393), and
    # `allocate_primary_keys` refuses the model rather than allocating from a non-integer maximum.
    @warn "inspectdb: no PormG field declares a primary key of this type; emitting " *
          "IDField(generated = false). A declared IDField will NOT match this column, so " *
          "makemigrations plans a retype unless the column is declared by hand." table = string(table_name) column = spec.name type = spec.raw
    return Models.IDField(generated = false, null = false, primary_key = true)
  end
end

# MySQL (#1130 phase 4c): an `IDField` is `BIGINT` there, `AUTO_INCREMENT` when the database generates
# it (`_column_identity(::PormGMySQL)`), so a fall-through key keeps its catalog identity as `generated`,
# as on PostgreSQL (#1393). A key of another type — an `INT`, a text key — says so: the next plan changes
# the column to PormG's, which MySQL refuses on a key another table's foreign key references (3780).
function _inspectdb_id_pk(conn::PormGMySQL, arm::Symbol, ctype::CanonicalType, spec::ColumnSpec,
                          table_name::AbstractString, indexed::Bool, default, db_default)::PormGField
  if !(ctype isa CInt64)
    @warn "inspectdb: an IDField is BIGINT on MySQL, and this primary key is not; emitting " *
          "IDField. A declared IDField will NOT match this column, so makemigrations plans a change to it " *
          "(which MySQL refuses on a key a foreign key references) unless the column is declared by hand." table = string(table_name) column = spec.name type = spec.raw
  end
  return Models.IDField(generated = spec.identity !== nothing, unique = true, null = false, db_index = true)
end

function _inspectdb_field(spec::ColumnSpec, table_name::AbstractString,
                          conn::_SQLEngine, indexed::Bool, default,
                          db_default = nothing)::PormGField
  ctype = spec.type
  nullable = spec.nullable
  arm = _inspectdb_key_arm(spec)
  if arm === :uuid_pk
    return Models.UUIDField(primary_key = true, unique = spec.unique, null = false,
                            db_index = indexed, default = default, db_default = db_default)
  elseif arm === :reference
    ref = spec.reference
    # The physical parent table is what the readers record; the binding is DERIVED from it, exactly
    # as both readers derived `.to` (#360/#390), so `_fk_target_binding` of the field agrees with
    # `ForeignKeyRef.binding` by construction.
    parent_table = ref.table === nothing ? something(ref.binding, "") : ref.table
    binding = Models._model_binding_name(parent_table)
    on_delete = _on_delete_from_clause(ref.on_delete)
    field = if spec.primary_key
      # A pk-fk is a `OneToOneField(primary_key = true)`, the Django profile-table shape (#409).
      # `null = false`: a key is conceptually NOT NULL, whatever SQLite happens to permit.
      Models.OneToOneField(binding; pk_field = ref.column, primary_key = true, unique = true,
                           null = false, on_delete = on_delete, default = default,
                           db_default = db_default, db_index = true)
    elseif spec.unique
      # A UNIQUE non-key foreign key IS a one-to-one (#417); both readers have said so since #409.
      Models.OneToOneField(binding; pk_field = ref.column, unique = true, null = nullable,
                           on_delete = on_delete, default = default, db_default = db_default,
                           db_index = indexed)
    else
      Models.ForeignKey(binding; pk_field = ref.column, null = nullable, on_delete = on_delete,
                        default = default, db_default = db_default, db_index = indexed)
    end
    field.to_table = parent_table
    return field
  elseif arm === :varchar_pk
    return Models.CharField(primary_key = true, max_length = ctype.length, unique = spec.unique,
                            null = false, db_index = indexed, default = default,
                            db_default = db_default)
  elseif arm === :id_pk
    return _inspectdb_id_pk(conn, arm, ctype, spec, table_name, indexed, default, db_default)
  end

  # `:generic` — by canonical type. `base` is the kwarg set every constructor accepts, so #496's
  # `db_default` reaches all sixteen generic types through this one line.
  base = (unique = spec.unique, null = nullable, default = default, db_default = db_default,
          db_index = indexed)
  if ctype isa CInt16
    return Models.PositiveSmallIntegerField(; base...)
  elseif ctype isa CInt32
    return any(c -> c isa NonNegativeCheck, spec.checks) ? Models.PositiveIntegerField(; base...) :
                                                            Models.IntegerField(; base...)
  elseif ctype isa CInt64
    # SQLite's INTEGER holds 64 bits and an `IntegerField` 32, so there the declared word chooses, and a default past
    # 32 bits says the column is the wide one. Both fields render as INTEGER, so neither choice plans a migration.
    wide = default isa Int64 && !(typemin(Int32) <= default <= typemax(Int32))
    return (wide || _declares_bigint(conn, spec.raw)) ? Models.BigIntegerField(; base...) : Models.IntegerField(; base...)
  elseif ctype isa CFloat64
    return Models.FloatField(; base...)
  elseif ctype isa CDecimal
    if ctype.precision !== nothing && ctype.scale !== nothing
      return Models.DecimalField(; base..., max_digits = ctype.precision, decimal_places = ctype.scale)
    end
    @warn "inspectdb: the column's numeric type carries no precision, which no DecimalField can " *
          "declare; emitting the constructor default. The first makemigrations will plan that width." table = string(table_name) column = spec.name type = spec.raw
    return Models.DecimalField(; base...)
  elseif ctype isa CBool
    return Models.BooleanField(; base...)
  elseif ctype isa CVarChar
    if ctype.length === nothing
      @warn "inspectdb: the column is a varchar without a length, which no CharField can declare; " *
            "emitting the constructor default. The first makemigrations will plan that length." table = string(table_name) column = spec.name type = spec.raw
      return Models.CharField(; base...)
    end
    return Models.CharField(; base..., max_length = ctype.length)
  elseif ctype isa CText
    return Models.TextField(; base...)
  elseif ctype isa CDate
    return Models.DateField(; base...)
  elseif ctype isa CDateTime
    return (_declares_naive_timestamp(conn) && !ctype.with_timezone) ?
           Models.DateTimeField(; base..., type = "TIMESTAMP") : Models.DateTimeField(; base...)
  elseif ctype isa CTime
    return Models.TimeField(; base...)
  elseif ctype isa CInterval
    return Models.DurationField(; base...)
  elseif ctype isa CUUID
    return Models.UUIDField(; base...)
  elseif ctype isa CJSON
    return Models.JSONField(; base...)
  elseif ctype isa CInet
    return Models.GenericIPAddressField(; base...)
  elseif ctype isa CCidr
    return Models.CIDRField(; base...)
  elseif ctype isa CTsVector
    return Models.SearchVectorField(; base...)
  elseif ctype isa CArray
    return Models.ArrayField(_inspectdb_array_element(ctype.element, spec, table_name, conn); base...)
  elseif ctype isa CBytes
    bound = findfirst(c -> c isa ByteLengthCheck, spec.checks)
    return bound === nothing ? Models.BinaryField(; base...) :
                               Models.BinaryField(; base..., max_length = spec.checks[bound].max_bytes)
  end
  # `CUnsupported`: nothing in PormG's vocabulary declares this column. Said out loud — the old
  # reader's silent `:TextField` fallback is how a declared `TextField` came to equal an `inet`
  # (before #28 gave `inet` a field of its own).
  @warn "inspectdb: the column's type has no PormG field type; emitting it as TextField. A declared " *
        "TextField will NOT match this column, so makemigrations plans a retype unless the column is " *
        "excluded or declared by hand." table = string(table_name) column = spec.name type = spec.raw
  return Models.TextField(; base...)
end

"""
    model_from_live(table::LiveTable, conn) -> PormGModel

The model `inspectdb` writes for a live table — every column through [`field_from_spec`](@ref), in
physical order (#544), plus the index bookkeeping `Model_to_str` and the planner's DROP INDEX path
read from `cache`. `convertSQLToModel` and `convert_schema_to_models` are this function applied to
what the readers return.
"""
function model_from_live(table::LiveTable, conn::_SQLEngine)::PormGModel
  fields = OrderedDict{String, Models.AnyField}()   # #1604: the closed field set
  for (col, spec) in table.columns
    fields[col] = field_from_spec(spec, table, conn)
  end
  model = Models.Model(table.name, fields)
  for (col, names) in table.indexes
    isempty(names) || (model.cache.index[col] = copy(names))
  end
  _attach_composite_indexes!(model, table.composites)
  _attach_check_constraints!(model, table.checks)   # #742
  return model
end
