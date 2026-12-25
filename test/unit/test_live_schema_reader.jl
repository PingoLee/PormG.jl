# ─────────────────────────────────────────────────────────────────────────────
# The live side of the migration diff is read straight into ColumnSpecs (#522, phase 3 of #507)
#
# Until #522 the introspection readers rebuilt a `PormGField` from the catalog through a type map
# that returned ONE struct per rendered type, and only then compiled it into a `ColumnSpec`. Phase 1
# made that lossiness stop mattering; phase 3 removes the round trip: `read_live_schema` returns
# `LiveTable`s of specs and `get_migration_plan` diffs against them, while `inspectdb` picks its
# struct from the spec through `field_from_spec`. Two laws pin the substitution, both hermetic:
#
#   1. READER ≡ COMPILER — a table PormG creates from a declared model reads back as the specs the
#      declared model compiles to, so a second makemigrations plans nothing. That IS convergence.
#   2. INSPECTDB ROUND-TRIPS — for every spec the reader produced, the field `field_from_spec`
#      chooses compiles back to that spec (where the declaration vocabulary can say it).
#
# SQLite runs both against a real temporary file; PostgreSQL's decoder runs against the synthetic
# rows `test_introspection_guards.jl` also uses (its live query is exercised by the integration
# suite). Mutation gates are stated per testset.
# ─────────────────────────────────────────────────────────────────────────────
using Test
using Logging
using PormG
using DataFrames
using JSON
using Dates
using TimeZones
import OrderedCollections: OrderedDict
import PormG: Models, Migrations, Dialect, PormGModel
import PormG: ColumnSpec, LiteralDefault, NoDefault, ExpressionDefault, CheckKind, NonNegativeCheck, ByteLengthCheck,
              ColumnIdentity, ForeignKeyRef
import PormG: CInt16, CInt32, CInt64, CFloat64, CDecimal, CBool, CText, CVarChar, CDate, CDateTime,
              CTime, CInterval, CUUID, CJSON, CBytes, CUnsupported
import PormG.ConnectionPool: SQLiteConnectionPool, fetch, close_pool!
import PormG.Migrations: LiveTable, read_live_schema, live_table, model_from_live, field_from_spec,
                         column_spec, column_delta, parse_canonical_type, convertSQLToModel,
                         convert_schema_to_models, get_migration_plan, _pg_live_table, _key_arm,
                         _integer_key_arm, _coerce_default, _PostgresEngine, _SQLiteEngine,
                         _sqlite_column_checks, check, _sqlite_user_table_names,
                         _pg_ownable_table_filter, _get_live_table_names, _PG_NON_NEGATIVE_CHECK_MATCH,
                         _PG_BYTE_LENGTH_CHECK_MATCH, _PG_BYTE_LENGTH_CHECK_BOUND
# The SQLite laws open a real (temporary) file. `runtests.jl` loads the weakdep extension for the
# whole suite; this guard is what makes the file runnable on its own.
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# Dispatch-only engines, the shape every planner unit test uses for its mocks — here the ones the
# readers themselves use when no connection is at hand.
const PG522 = _PostgresEngine()
const SL522 = _SQLiteEngine()

_settings522() = (s = PormG.Configuration.Settings(); s.change_db = true; s)
_schema522(models...) = Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}(
  Symbol(PormG.Models.model_table_name(m)) => Dict{Symbol, Union{Bool, PormGModel}}(:model => m, :exist => false)
  for m in models)

# Create the models' tables from PormG's OWN plan — `CREATE TABLE`, the per-field indexes, the
# constraints — so the catalog holds exactly what a real `migrate` would have left behind.
function _create_from_plan!(pool, models...)
  plan = get_migration_plan(LiveTable[], _schema522(models...), pool, _settings522(); interactive = false)
  for m in models
    for (_, sql) in get(plan, Symbol(PormG.Models.model_table_name(m)), OrderedDict{String, String}())
      fetch(pool, sql)
    end
  end
  return plan
end

# The parent every foreign key below points at, and the model the SQLite laws run over: every
# concrete field type PormG can put in a column (the 25 structs minus ManyToMany, a join table),
# each with the kwargs that make it a distinct column, plus a literal default of every family —
# the default is the slot where the live side has to land on the exact Julia value a declaration
# stores, and a naive `DateTime` is the case that never converged before (#522).
_races522() = Models.Model("races"; id = Models.IDField(), year = Models.IntegerField())
_probe522(races) = Models.Model("probe";
  id          = Models.IDField(),
  n_int       = Models.IntegerField(default = 7),
  n_big       = Models.BigIntegerField(null = true),
  n_pos       = Models.PositiveIntegerField(default = 3),
  n_small     = Models.PositiveSmallIntegerField(),
  s_char      = Models.CharField(max_length = 40, default = "x"),
  s_char_ix   = Models.CharField(max_length = 12, db_index = true),
  s_url       = Models.URLField(max_length = 60),
  s_slug      = Models.SlugField(max_length = 30, unique = true),
  s_text      = Models.TextField(null = true),
  s_email     = Models.EmailField(),
  s_image     = Models.ImageField(),
  b_bool      = Models.BooleanField(default = true),
  d_date      = Models.DateField(default = Date(2024, 1, 2)),
  d_datetime  = Models.DateTimeField(default = DateTime(2024, 1, 2, 3, 4, 5)),
  d_time      = Models.TimeField(default = Time(12, 30)),
  d_duration  = Models.DurationField(null = true),
  f_dec       = Models.DecimalField(max_digits = 8, decimal_places = 3, default = 2.5),
  f_float     = Models.FloatField(default = 1.5),
  u_uuid      = Models.UUIDField(default = "123e4567-e89b-12d3-a456-426614174000"),
  j_json      = Models.JSONField(null = true),
  y_blob      = Models.BinaryField(max_length = 4, null = true),
  y_blob_free = Models.BinaryField(null = true),
  race        = Models.ForeignKey(races, pk_field = "id", on_delete = PormG.CASCADE),
  race_unique = Models.OneToOneField(races, pk_field = "id", null = true, on_delete = PormG.DO_NOTHING),
  race_loose  = Models.ForeignKey(races, pk_field = "id", db_constraint = false, null = true))

# ─────────────────────────────────────────────────────────────────────────────
# Law 1 on SQLite: the reader agrees with the compiler for every field PormG can write
# The table is created from PormG's own plan, read back through the production entry point
# (`read_live_schema`, no model in sight), and every column's spec is compared to what the
# declaration compiles to — naming the column AND the facet on failure. Then the whole thing goes
# through `get_migration_plan` the way `makemigrations` calls it, and must plan nothing.
# Mutation gate: revert `_sqlite_column_checks` to the byte-bound-only parser and `n_pos`/`n_small`
# report `:checks`; drop `_literal_default`'s UTC fold and `d_datetime` reports `:default`; read
# `db_index` off a struct default again and `race_loose`'s index set changes.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite: a table PormG created reads back as the specs its model compiles to (#522)" begin
  mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "law1.sqlite"); pool_size = 1)
    try
      races = _races522()
      probe = _probe522(races)
      _create_from_plan!(pool, races, probe)

      live = read_live_schema(pool; include_table = ["races", "probe"])
      by = Dict(t.name => t for t in live)
      @test Set(keys(by)) == Set(["races", "probe"])
      probe_live = by["probe"]

      # Column by column — the failure names the column and the facet, not just "differs".
      for (key, field) in probe.fields
        col = Models.field_db_column(field, key)
        @test haskey(probe_live.columns, col)
        haskey(probe_live.columns, col) || continue
        @test (col, column_delta(field, probe_live.columns[col], pool; name = col).changed) == (col, Symbol[])
        @test column_spec(field, pool; name = col) == probe_live.columns[col]
      end
      # Physical order survives (#544): the catalog order is the declaration order.
      @test collect(keys(probe_live.columns)) == [Models.field_db_column(f, k) for (k, f) in probe.fields]
      # The index facts: every non-key `db_index` column has its index, nothing else does, and the
      # relational columns are there because `_add_constrains` created one, not because a reader
      # stamped `db_index = true` on them.
      expected_ix = Set(Models.field_db_column(f, k) for (k, f) in probe.fields if f.db_index && !f.primary_key)
      @test Set(keys(probe_live.indexes)) == expected_ix
      @test all(v -> !isempty(v), values(probe_live.indexes))

      # THE convergence assertion, through the production entry point: nothing to plan.
      plan = get_migration_plan(live, _schema522(races, probe), pool, _settings522(); interactive = false)
      @test all(isempty, values(plan))

      # ── Law 2: inspectdb round-trips every spec the reader produced ──
      for (col, spec) in probe_live.columns
        field = field_from_spec(spec, probe_live, pool)
        @test (col, column_spec(field, pool; name = col) == spec) == (col, true)
      end
      # …and the regenerated models converge against their own database, as `inspectdb` promises.
      regenerated = convert_schema_to_models(pool; include_table = ["races", "probe"])
      plan2 = get_migration_plan(live, _schema522(regenerated...), pool, _settings522(); interactive = false)
      @test all(isempty, values(plan2))
      # The struct choices, on this engine: an integer key is an IDField; `INTEGER` is IntegerField.
      regen = Dict(m.name => m for m in regenerated)["probe"]
      @test regen.fields["id"] isa Models.sIDField
      @test regen.fields["n_big"] isa Models.sIntegerField
      @test regen.fields["race"] isa Models.sForeignKey && regen.fields["race"].to_table == "races"
      @test regen.fields["race_unique"] isa Models.sOneToOneField
      @test regen.fields["y_blob"].max_length == 4
      @test regen.fields["d_datetime"].default == ZonedDateTime(DateTime(2024, 1, 2, 3, 4, 5), tz"UTC")
    finally
      # Release the SQLite handle so mktempdir can delete the temp DB on Windows (WAL keeps it open).
      close_pool!(pool)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite: the word an integer column was declared with chooses the field `inspectdb` writes, and never plans a change
# A table made by hand with each spelling, with and without a default, read through `read_live_schema`. Expected fields:
# `BIGINT` and `INT8`, in any case, are a `BigIntegerField`; `INTEGER` and `INT` an `IntegerField`, unless the default needs
# more than 32 bits; the key, the foreign key and the `>= 0` column are what they were. Expected plan: none, whether the
# model is the imported one, all `BigIntegerField`, or all `IntegerField` (a file imported before this rule).
# Why: every writer refuses more than 32 bits in an `IntegerField`, so importing a `BIGINT` column as one lost what the
# column said. The four words stay one canonical type (#503): a second one would rebuild every such table.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite: inspectdb reads a BIGINT column as a BigIntegerField, and no declaration of it plans a change" begin
  mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "bigint.sqlite"); pool_size = 1)
    try
      PormG.fetch(pool, "CREATE TABLE race (raceid INTEGER PRIMARY KEY)")
      PormG.fetch(pool, """CREATE TABLE lap (lapid BIGINT PRIMARY KEY, raceid BIGINT REFERENCES race (raceid),
        big BIGINT, big_lower bigint, big_mixed BigInt NOT NULL, big_sized BIGINT(20), eight INT8, eight_lower int8 NOT NULL,
        big_default BIGINT DEFAULT 7, eight_default INT8 NOT NULL DEFAULT 7, big_wide BIGINT DEFAULT 1099511627776,
        plain INTEGER, plain_lower integer NOT NULL, short INT, plain_default INTEGER DEFAULT 7, short_default INT NOT NULL DEFAULT 7,
        plain_wide INTEGER DEFAULT 1099511627776, positive INTEGER UNSIGNED CHECK (positive >= 0))""")
      live = read_live_schema(pool; include_table = ["race", "lap"])
      lap = only(t for t in live if t.name == "lap")
      wide = ["big", "big_lower", "big_mixed", "big_sized", "eight", "eight_lower", "big_default", "eight_default",
              "big_wide", "plain_wide"]
      plain = ["plain", "plain_lower", "short", "plain_default", "short_default"]
      field(col) = field_from_spec(lap.columns[col], lap, pool)
      for col in wide;  @test (col, typeof(field(col))) == (col, Models.sBigIntegerField); end
      for col in plain; @test (col, typeof(field(col))) == (col, Models.sIntegerField); end
      @test field("big_default").default == 7 && field("plain_default").default == 7 && field("big_wide").default == 2^40
      @test !field("big_mixed").null && field("big").null
      # The arms the word does not reach.
      @test field("lapid") isa Models.sIDField && field("raceid") isa Models.sForeignKey
      @test field("positive") isa Models.sPositiveIntegerField
      # One canonical type for every spelling: the difference is the field's alone.
      @test all(col -> lap.columns[col].type == PormG.Kernel.CInt64(), [wide; plain])

      # Nothing to plan: the imported models; then every such column declared one way, then the other.
      planned(models) = get_migration_plan(live, _schema522(models...), pool, _settings522(); interactive = false)
      imported = convert_schema_to_models(pool; include_table = ["race", "lap"])
      @test all(isempty, values(planned(imported)))
      for F in (Models.BigIntegerField, Models.IntegerField)
        models = convert_schema_to_models(pool; include_table = ["race", "lap"])
        model = only(m for m in models if m.name == "lap")
        for col in [wide; plain]
          col in ("big_wide", "plain_wide") && F === Models.IntegerField && continue   # its default does not fit
          f = field(col)
          model.fields[col] = F(null = f.null, default = f.default)
        end
        @test (F, all(isempty, values(planned(models)))) == (F, true)
      end
      # The check can fail: a type that is another one is planned.
      models = convert_schema_to_models(pool; include_table = ["race", "lap"])
      only(m for m in models if m.name == "lap").fields["big"] = Models.FloatField(null = true)
      @test !all(isempty, values(planned(models)))
    finally
      close_pool!(pool)   # releases the handle, so mktempdir can delete the file on Windows
    end
  end
end

# ── Synthetic PostgreSQL rows, the same shape `test_introspection_guards.jl` builds (#455) ──────
_col522(name, type; notnull = false, default = nothing, identity = "", unique = false,
        non_negative_check = false, byte_limit = nothing) =
  Dict{String, Any}("name" => name, "type" => type, "notnull" => notnull, "default" => default,
                    "identity" => identity, "unique" => unique,
                    "non_negative_check" => non_negative_check, "byte_limit" => byte_limit)
_fk522(column, table, pk; on_delete = "a") =
  Dict{String, Any}("column" => column, "table" => table, "pk" => pk, "on_delete" => on_delete)
_ix522(column, name) = Dict{String, Any}("column" => column, "name" => name)
function _row522(; table_name, columns, primary_keys, foreign_keys = missing, indexes = missing)
  df = DataFrame(
    table_name   = [table_name],
    columns      = [JSON.json(columns)],
    primary_keys = [JSON.json(primary_keys)],
    foreign_keys = [foreign_keys isa AbstractVector ? JSON.json(foreign_keys) : foreign_keys],
    indexes      = [indexes isa AbstractVector ? JSON.json(indexes) : indexes])
  return df[1, :]
end

# ─────────────────────────────────────────────────────────────────────────────
# Law 1 on PostgreSQL: the row decoder compiles to the specs the declared side compiles to
# Hermetic — the decoder is fed the JSON the schema query transports, as `format_type` spells the
# types and `pg_get_expr` spells the defaults. The live query itself is the integration suite's job.
# Mutation gate: route the type through the old alias table and `d_tz` reports `:type` (both
# timestamp spellings folded to a naive `timestamp`); drop `attidentity` from the id_pk arm and
# `id` reports `:identity`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: the row decoder compiles to the specs the declared side compiles to (#522)" begin
  row = _row522(table_name = "probe",
    columns = [_col522("id", "bigint"; notnull = true, identity = "d"),
               _col522("n_int", "integer"; notnull = true, default = "7"),
               _col522("n_pos", "integer"; notnull = true, non_negative_check = true),
               _col522("n_small", "smallint"; notnull = true, non_negative_check = true),
               _col522("s_char", "character varying(40)"; notnull = true, default = "'x'::character varying"),
               _col522("s_text", "text"),
               _col522("b_bool", "boolean"; notnull = true, default = "true"),
               _col522("d_date", "date"; notnull = true, default = "'2024-01-02'::date"),
               _col522("d_tz", "timestamp with time zone"; notnull = true,
                       default = "'2024-01-02 03:04:05+00'::timestamp with time zone"),
               _col522("d_naive", "timestamp without time zone"; notnull = true,
                       default = "'2024-01-02 03:04:05'::timestamp without time zone"),
               _col522("d_time", "time without time zone"; notnull = true),
               _col522("d_dur", "interval"),
               _col522("f_dec", "numeric(8,3)"; notnull = true),
               _col522("f_float", "double precision"; notnull = true),
               _col522("u_uuid", "uuid"; notnull = true),
               _col522("j_json", "jsonb"),
               _col522("y_blob", "bytea"; byte_limit = 4),
               _col522("race_id", "bigint"; notnull = true),
               _col522("twin_id", "bigint"; unique = true)],
    primary_keys = ["id"],
    foreign_keys = [_fk522("race_id", "races", "id"; on_delete = "c"), _fk522("twin_id", "races", "id")],
    indexes = [_ix522("race_id", "probe_race_id_idx")])
  live = _pg_live_table(row)
  races = _races522()
  declared = Dict(
    "id"      => Models.IDField(),
    "n_int"   => Models.IntegerField(default = 7),
    "n_pos"   => Models.PositiveIntegerField(),
    "n_small" => Models.PositiveSmallIntegerField(),
    "s_char"  => Models.CharField(max_length = 40, default = "x"),
    "s_text"  => Models.TextField(null = true),
    "b_bool"  => Models.BooleanField(default = true),
    "d_date"  => Models.DateField(default = Date(2024, 1, 2)),
    # Declared naive: PormG's convention is UTC, and the catalog renders the stored instant its own
    # way (space separator, `+00`, no milliseconds) — the shape that never converged before #522.
    "d_tz"    => Models.DateTimeField(default = DateTime(2024, 1, 2, 3, 4, 5)),
    "d_naive" => Models.DateTimeField(type = "TIMESTAMP", default = DateTime(2024, 1, 2, 3, 4, 5)),
    "d_time"  => Models.TimeField(),
    "d_dur"   => Models.DurationField(null = true),
    "f_dec"   => Models.DecimalField(max_digits = 8, decimal_places = 3),
    "f_float" => Models.FloatField(),
    "u_uuid"  => Models.UUIDField(),
    "j_json"  => Models.JSONField(null = true),
    "y_blob"  => Models.BinaryField(max_length = 4, null = true),
    "race_id" => Models.ForeignKey(races, pk_field = "id", on_delete = PormG.CASCADE),
    "twin_id" => Models.OneToOneField(races, pk_field = "id", null = true, on_delete = PormG.DO_NOTHING))
  @test Set(keys(live.columns)) == Set(keys(declared))
  for (col, field) in declared
    @test (col, column_delta(field, live.columns[col], PG522; name = col).changed) == (col, Symbol[])
  end
  @test live.indexes == Dict("race_id" => ["probe_race_id_idx"])
  @test live.columns["id"].identity == ColumnIdentity(true, false, false)
  @test live.columns["race_id"].reference == ForeignKeyRef("races", "races", "id", "CASCADE")
  # inspectdb's struct choices on THIS engine: `bigint` is a BigIntegerField, the naive timestamp
  # keeps its flavour, and the defaults come back as the values a declaration holds.
  m = convertSQLToModel(row)
  @test m.fields["id"] isa Models.sIDField && m.fields["id"].generated
  @test m.fields["race_id"] isa Models.sForeignKey && m.fields["twin_id"] isa Models.sOneToOneField
  @test m.fields["d_naive"].type == "TIMESTAMP" && m.fields["d_tz"].type == "TIMESTAMPTZ"
  @test m.fields["n_int"].default == 7 && m.fields["d_date"].default == Date(2024, 1, 2)
  @test m.fields["b_bool"].default === true
  @test m.cache.index == Dict{String, Vector{String}}("race_id" => ["probe_race_id_idx"])
end

# ─────────────────────────────────────────────────────────────────────────────
# The type vocabulary: catalog spellings parse to concrete types; the unsupported list is deliberate
# `parse_canonical_type` is the readers' whole type map now, so every spelling the retired forward
# maps and alias table accepted is asserted here as the canonical type it becomes — and the
# spellings PormG never renders are asserted as `CUnsupported`, because a declared `CharField` must
# NOT silently equate to a `char(8)` column the way the old reverse map made it.
# Mutation gate: drop the tail-after-paren fix in `_split_rendered_type` and the
# `timestamp(6) with time zone` case parses naive.
# ─────────────────────────────────────────────────────────────────────────────
@testset "catalog spellings parse to concrete types; the unsupported ones are the deliberate list (#522)" begin
  pg = raw -> parse_canonical_type(raw, PG522)
  # PostgreSQL `format_type` output, including the aliases the retired table used to rewrite.
  @test pg("smallint") == CInt16() && pg("int2") == CInt16()
  @test pg("integer") == CInt32() && pg("int4") == CInt32() && pg("serial") == CInt32()
  @test pg("bigint") == CInt64() && pg("int8") == CInt64() && pg("bigserial") == CInt64()
  @test pg("character varying(120)") == CVarChar(120)
  @test pg("character varying") == CVarChar(nothing)            # lengthless: read as it is, not as 250
  @test pg("text") == CText()
  @test pg("timestamp with time zone") == CDateTime(true)
  @test pg("timestamp(6) with time zone") == CDateTime(true)     # precision in the MIDDLE
  @test pg("timestamp without time zone") == CDateTime(false)
  @test pg("timestamp(3) without time zone") == CDateTime(false)
  @test pg("time without time zone") == CTime() && pg("time with time zone") == CTime() && pg("timetz") == CTime()
  @test pg("interval") == CInterval() && pg("interval day to second") == CInterval()
  @test pg("double precision") == CFloat64() && pg("real") == CFloat64()
  @test pg("numeric(10,2)") == CDecimal(10, 2)
  @test pg("numeric") == CDecimal(nothing, nothing)               # unparameterised: read as it is
  @test pg("boolean") == CBool() && pg("date") == CDate() && pg("uuid") == CUUID()
  @test pg("json") == CJSON() && pg("jsonb") == CJSON() && pg("bytea") == CBytes()
  # #28: the network types PormG renders since GenericIPAddressField / CIDRField. `inet` sat in the
  # unsupported loop below until then.
  @test pg("inet") == PormG.CInet() && pg("cidr") == PormG.CCidr()
  # #28: `ArrayField` renders an array of its element, so `integer[]` left the unsupported loop below;
  # an array of an element no ArrayField declares (`smallint[]`) took its place there.
  @test pg("integer[]") == PormG.CArray(CInt32())
  # #1021: `SearchVectorField` renders `tsvector`, so it reads back as its own kind.
  @test pg("tsvector") == PormG.CTsVector()
  # Deliberately unsupported — PormG never renders them, so a declaration must not match them.
  for raw in ("character(8)", "bpchar", "smallint[]", "bit(1)", "macaddr", "citext", "tsquery")
    @test (raw, pg(raw) isa CUnsupported) == (raw, true)
  end

  sl = raw -> parse_canonical_type(raw, SL522)
  # SQLite declared types as `PRAGMA table_info` reports them (the reader upper-cases first).
  @test sl("INTEGER") == CInt64() && sl("INT") == CInt64() && sl("BIGINT") == CInt64()
  @test sl("INTEGER UNSIGNED") == CInt32() && sl("SMALLINT") == CInt16()
  @test sl("TEXT") == CText() && sl("VARCHAR") == CText() && sl("CLOB") == CText()
  @test sl("TEXT(20)") == CVarChar(20) && sl("VARCHAR(255)") == CVarChar(255) && sl("NVARCHAR(10)") == CVarChar(10)
  @test sl("NUMERIC") == CDecimal(nothing, nothing) && sl("DECIMAL(10,2)") == CDecimal(10, 2)
  @test sl("REAL") == CFloat64() && sl("DOUBLE") == CFloat64() && sl("FLOAT") == CFloat64()
  @test sl("BOOLEAN") == CBool() && sl("BOOL") == CBool()
  @test sl("DATE") == CDate() && sl("TIME") == CTime() && sl("INTERVAL") == CInterval()
  @test sl("DATETIME") == CDateTime(false) && sl("TIMESTAMP") == CDateTime(false)
  @test sl("UUID") == CUUID() && sl("JSON") == CJSON() && sl("JSONB") == CJSON() && sl("BLOB") == CBytes()
  for raw in ("", "MEDIUMINT", "BIT")
    @test (raw, sl(raw) isa CUnsupported) == (raw, true)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The CHECK facts are read from the DDL, however the column is spelled
# `PRAGMA table_info` cannot see a CHECK, and the two PormG renders are schema facts the diff
# compares. Read as facts (an adopted `SMALLINT` without its `>= 0` compiles without it), keyed
# lower-case (#531) and in all four identifier spellings, because an adopted schema wrote them.
# ─────────────────────────────────────────────────────────────────────────────
@testset "_sqlite_column_checks reads the two CHECK facts, however the column is spelled (#522)" begin
  ddl = """CREATE TABLE "t" ("a" INTEGER UNSIGNED CHECK ("a" >= 0), [b] SMALLINT CHECK ([B] >= 0), c BLOB CHECK (length(c) <= 8), "d" TEXT CHECK (length("d") <= 3), e INTEGER)"""
  checks = _sqlite_column_checks(ddl)
  @test checks["a"] == [NonNegativeCheck()]
  @test checks["b"] == [NonNegativeCheck()]          # spelled `[B]` in the CHECK, `[b]` in the definition
  @test checks["c"] == [ByteLengthCheck(8)]
  @test checks["d"] == [ByteLengthCheck(3)]          # found here; the reader keeps it only on a BLOB
  @test !haskey(checks, "e")
  @test _sqlite_column_checks(nothing) == Dict{String, Vector{CheckKind}}()
end

# ─────────────────────────────────────────────────────────────────────────────
# Defaults: the fix that rides along, and the standing drop policy — with check() in agreement
# A `DATE … DEFAULT '2024-01-02'` column used to abort the WHOLE schema read (a `MethodError` out of
# `DateField`'s converter, which is not the `FieldValidationError` the drop guard catches). It reads
# as a `Date` now.
#
# #496 SPLIT THE TWO REMAINING CASES APART, and keeping them distinguishable is the point of this
# testset. A LITERAL the type cannot hold (`INTEGER DEFAULT 'abc'`) is still dropped, still out
# loud. A SQL EXPRESSION is no longer dropped at all — it is carried as an `ExpressionDefault` and
# reaches the models file as `db_default=`. They used to share an outcome and a warning; they now
# differ in both, which is the whole of #496, and a test that could not tell them apart would miss
# a regression in either direction. `check` reports the expression from the same classification and
# warns nothing itself.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a DATE literal default reads; a bad literal drops; an expression is carried (#522, #496)" begin
  mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "defaults.sqlite"); pool_size = 1)
    try
      fetch(pool, """CREATE TABLE "d" ("id" INTEGER PRIMARY KEY AUTOINCREMENT,
                                      "day" DATE DEFAULT '2024-01-02',
                                      "n" INTEGER DEFAULT 'abc',
                                      "created" DATETIME DEFAULT CURRENT_TIMESTAMP,
                                      "note" TEXT DEFAULT 'n');""")
      # ONE column warns now: `n`, a literal an INTEGER column cannot hold. `created` used to warn
      # beside it and no longer does — it is an EXPRESSION, and #496 represents those.
      live = @test_logs (:warn, r"could not be represented") match_mode=:all read_live_schema(pool; include_table = ["d"])
      cols = live[1].columns
      @test cols["day"].default == LiteralDefault(Date(2024, 1, 2))
      @test cols["n"].default == NoDefault()
      # The #496 half: carried, canonical, and NOT a literal — a `LiteralDefault("CURRENT_TIMESTAMP")`
      # here would be the exact corruption #475 removed, re-rendering as `DEFAULT 'CURRENT_TIMESTAMP'`.
      @test cols["created"].default == ExpressionDefault("CURRENT_TIMESTAMP")
      @test cols["note"].default == LiteralDefault("n")
      # The declared side converges with the fixed read.
      @test isempty(column_delta(Models.DateField(default = Date(2024, 1, 2), null = true), cols["day"], pool; name = "day").changed)
      # inspectdb hands the Date to the constructor.
      @test convertSQLToModel(pool, "d").fields["day"].default == Date(2024, 1, 2)
      # `check` reports exactly the expression, from the readers' own classifier, and warns nothing.
      result = @test_logs min_level = Logging.Warn check(pool, _settings522(); include_table = ["d"])
      @test [(f.table, f.columns) for f in result.findings] == [("d", ["created"])]
    finally
      close_pool!(pool)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Review finding: a non-integer key is read as its declaration compiles, and inspectdb keeps it
# A `UUIDField(primary_key = true)` renders a bare `TEXT PRIMARY KEY` on SQLite. The first cut of the
# reader gave EVERY fall-through key the `IDField`'s identity and `unique = true` — so this table
# rebuilt on every run, and `inspectdb` regenerated the key as an `IDField` whose plan poured uuids
# into a rowid. Now only an INTEGER key on that arm takes the literals; a TEXT key compiles no
# identity and the pragma's `unique`, and `inspectdb` picks the one declaration that renders it.
# Mutation gate: drop the `_integer_key_arm` gate in `_sqlite_live_table` and `sid` reports
# `[:unique, :identity]`; drop the `CText` arm in `_inspectdb_field` and the regenerated key is an
# `IDField`, whose plan is a rebuild.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite: a UUID or CharField key reads as its declaration compiles, and inspectdb keeps it (#522)" begin
  mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "keys.sqlite"); pool_size = 1)
    try
      session = Models.Model("session"; sid = Models.UUIDField(primary_key = true), who = Models.CharField(max_length = 10))
      natural = Models.Model("natural"; code = Models.CharField(primary_key = true, max_length = 8), label = Models.CharField(max_length = 20))
      _create_from_plan!(pool, session, natural)
      live = read_live_schema(pool; include_table = ["session", "natural"])
      by = Dict(t.name => t for t in live)

      sid = by["session"].columns["sid"]
      @test sid.primary_key && sid.identity === nothing && sid.unique == false
      @test !_integer_key_arm(_key_arm(true, sid.type, false), sid.type)
      @test isempty(column_delta(session.fields["sid"], sid, pool; name = "sid").changed)
      @test isempty(column_delta(natural.fields["code"], by["natural"].columns["code"], pool; name = "code").changed)
      plan = get_migration_plan(live, _schema522(session, natural), pool, _settings522(); interactive = false)
      @test all(isempty, values(plan))

      # inspectdb: the one lengthless textual key PormG can declare is `UUIDField`; a sized one is a
      # `CharField` — and the regenerated file converges against its own database.
      regen = Dict(m.name => m for m in convert_schema_to_models(pool; include_table = ["session", "natural"]))
      @test regen["session"].fields["sid"] isa Models.sUUIDField && regen["session"].fields["sid"].primary_key
      @test regen["natural"].fields["code"] isa Models.sCharField && regen["natural"].fields["code"].max_length == 8
      plan2 = get_migration_plan(live, _schema522(regen["session"], regen["natural"]), pool, _settings522(); interactive = false)
      @test all(isempty, values(plan2))
    finally
      close_pool!(pool)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# Review finding: a catalog-rendered timestamp default coerces to the instant a declaration stores
# PostgreSQL deparses a stored `timestamptz` default as `2024-05-06 07:08:09+00` — a spelling the
# constructor's converter did not parse before #1927, so a declared `DateTimeField(default = …)`
# planned `SET DEFAULT` on every run. A reader of the catalog's own (`_parse_catalog_timestamp`) took
# that shape until #1929; the converter (`normalize_datetime_default`) reads it now, and these rows
# pin that the instants did not move when that reader went.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a catalog-rendered timestamp default coerces to the instant a declaration stores (#522)" begin
  utc = ZonedDateTime(DateTime(2024, 5, 6, 7, 8, 9), tz"UTC")
  @test _coerce_default("2024-05-06 07:08:09+00", CDateTime(true)) == utc
  @test _coerce_default("2024-05-06 07:08:09.5-03", CDateTime(true)) == ZonedDateTime(DateTime(2024, 5, 6, 10, 8, 9, 500), tz"UTC")
  @test _coerce_default("2024-05-06 07:08:09+05:30", CDateTime(true)) == ZonedDateTime(DateTime(2024, 5, 6, 1, 38, 9), tz"UTC")
  @test _coerce_default("2024-05-06 07:08:09", CDateTime(false)) == DateTime(2024, 5, 6, 7, 8, 9)
  @test _coerce_default("2024-05-06T07:08:09.000+00:00", CDateTime(true)) == utc
  # …and through `_literal_default`, both spellings of one instant are one default.
  @test Migrations._literal_default(_coerce_default("2024-05-06 07:08:09+00", CDateTime(true))) ==
        Migrations._literal_default(DateTime(2024, 5, 6, 7, 8, 9))
end

# ─────────────────────────────────────────────────────────────────────────────
# Loose end 3 of #522: every producer of the SQLite rebuild renders the same SQL for one model
# The `"Alter table: <model>"` entry survives as whichever registration lands LAST, and three
# producers register it — the column alteration, a new SQLite foreign-key column (#514) and the
# deletion of a constrained column. Each renders from the DESIRED model, so they are equivalent
# today; nothing enforced it. This does: the rebuild core (index DDL and the foreign-key check
# stripped) is byte-identical across the three, and equal to `Dialect.rebuild_table` itself.
# ─────────────────────────────────────────────────────────────────────────────
@testset "every producer of the SQLite rebuild renders the same SQL for one desired model (#522)" begin
  mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "rebuild.sqlite"); pool_size = 1)
    try
      races = _races522()
      _create_from_plan!(pool, races)
      desired = Models.Model("car"; id = Models.IDField(), name = Models.CharField(max_length = 20),
                             race = Models.ForeignKey(races, pk_field = "id"))
      variants = (
        # the alteration producer: `name` is narrower live
        "alter"  => Models.Model("car"; id = Models.IDField(), name = Models.CharField(max_length = 10),
                                 race = Models.ForeignKey(races, pk_field = "id")),
        # the add-field producer: a new foreign-key column on SQLite needs the rebuild (#514)
        "add"    => Models.Model("car"; id = Models.IDField(), name = Models.CharField(max_length = 20)),
        # the deletion producer: an extra constrained column goes away
        "delete" => Models.Model("car"; id = Models.IDField(), name = Models.CharField(max_length = 20),
                                 race = Models.ForeignKey(races, pk_field = "id"),
                                 extra = Models.ForeignKey(races, pk_field = "id", null = true)))
      core(sql) = join(filter(l -> !(startswith(l, "CREATE INDEX") || startswith(l, "PRAGMA")),
                              split(String(sql), "\n")), "\n")
      cores = Dict{String, String}()
      for (label, live_model) in variants
        fetch(pool, "DROP TABLE IF EXISTS \"car\";")
        _create_from_plan!(pool, live_model)
        live = read_live_schema(pool; include_table = ["car", "races"])
        plan = get_migration_plan(live, _schema522(races, desired), pool, _settings522(); interactive = false)
        @test haskey(plan, :car) && haskey(plan[:car], "Alter table: car")
        haskey(plan, :car) && haskey(plan[:car], "Alter table: car") || continue
        cores[label] = core(plan[:car]["Alter table: car"])
      end
      @test length(Set(values(cores))) == 1
      @test all(c -> c == core(Dialect.rebuild_table(pool, desired)), values(cores))
    finally
      close_pool!(pool)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The adapter: a hand-built model is read as a live table, index names included
# `get_migration_plan(::Vector{PormGModel}, …)` is how the planner's tests and the golden corpus
# hand-build the live side; it must carry the same facts the readers would — the specs, `db_index`
# as index presence, `cache.index` as the live index name — and agree with the LiveTable form.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a hand-built live model reads as a LiveTable, and both plan entry points agree (#522)" begin
  races = _races522()
  m = Models.Model("car"; id = Models.IDField(), name = Models.CharField(max_length = 20, db_index = true),
                   race = Models.ForeignKey(races, pk_field = "id"), tag = Models.CharField(max_length = 5))
  m.cache.index["name"] = ["car_name_idx"]
  t = live_table(m, PG522)
  @test t.name == "car"
  @test collect(keys(t.columns)) == ["id", "name", "race", "tag"]
  # `name` has a known index name; `race` is indexed by constructor default with no name known;
  # `tag` declares none; the key is never listed.
  @test t.indexes == Dict{String, Vector{String}}("name" => ["car_name_idx"], "race" => String[])
  @test t.columns["name"] == column_spec(m.fields["name"], PG522; name = "name")
  @test t.columns["race"].reference == ForeignKeyRef("races", "races", "id", "NO ACTION")
  # The two entry points agree on a converged pair — the diff is empty either way.
  settings = _settings522()
  p1 = get_migration_plan(PormGModel[m], _schema522(m), PG522, settings; interactive = false)
  p2 = get_migration_plan(LiveTable[t], _schema522(m), PG522, settings; interactive = false)
  @test p1 == p2
  @test all(isempty, values(p1))
end

# ─────────────────────────────────────────────────────────────────────────────
# The adapter compiles DECLARED composites the way the planner will (#161)
# `live_table(model)` is how the planner's tests hand-build a live side, so its composites must be
# what a table created from `model` reads back as: physical columns (a `db_column` is the column,
# not the field key), the derived name when the declaration gives none, every `UniqueConstraint`
# beside every `Index`, and the synthesized join table's own unique index. Before #161 it read
# `cache.composite_indexes` alone, by field key, and threw a MethodError on `name = nothing`.
# Mutation gate: pass field keys instead of `Models.model_column` and `("race", "yr")` reads
# `("race", "year")`; drop the `unique_constraints` loop and the first two entries vanish.
# ─────────────────────────────────────────────────────────────────────────────
@testset "live_table carries the declared composites in physical terms (#161)" begin
  races = _races522()
  m = Models.Model("lap";
    id    = Models.IDField(),
    race  = Models.ForeignKey(races, pk_field = "id"),
    year  = Models.IntegerField(db_column = "yr"),
    lap   = Models.IntegerField(),
    constraints = [Models.UniqueConstraint(fields = ("race", "lap")),                 # derived name
                   Models.UniqueConstraint(fields = ("lap",), name = "lap_only_uq")],  # explicit, one field
    indexes = [Models.Index(fields = ("race", "year"))])                                # derived, db_column
  t = live_table(m, PG522)
  @test [(c.name, c.columns, c.unique, c.constraint) for c in t.composites] == [
    ("lap_race_lap_uniq", ["race", "lap"], true,  false),
    ("lap_only_uq",       ["lap"],         true,  false),
    ("lap_race_yr_idx",   ["race", "yr"],  false, false)]
  # The declared side's compiler agrees, and it records which names were WRITTEN — the only ones a
  # live name mismatch may rename.
  @test [(d.name, d.explicit) for d in Migrations.declared_composites(m)] ==
        [("lap_race_lap_uniq", false), ("lap_only_uq", true), ("lap_race_yr_idx", false)]

  # A synthesized ManyToManyField join table: its unique index is declared, and DERIVED — PormG
  # chose that name, so a join table adopted from Django under Django's name must not be renamed.
  through = Models.Model("car_driver"; id = Models.IDField(),
                         car_id = Models.IntegerField(), driver_id = Models.IntegerField())
  through.cache.many_to_many_auto = Models.AutoJoinTable(
    "driver", "car_id", "driver_id", "car_driver_car_id_driver_id_uniq")
  @test [(d.name, d.columns, d.unique, d.explicit) for d in Migrations.declared_composites(through)] ==
        [("car_driver_car_id_driver_id_uniq", ["car_id", "driver_id"], true, false)]
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL: `_pg_composite_indexes` classifies what the catalog returns (#161)
# The live query runs only in the integration suite, so the Julia half — which shapes are read, as
# what, and which are refused WHOLE — is pinned here over synthetic catalog rows, one per (index,
# key column), exactly as the query returns them. Three unique shapes partition against the column
# readers: a bare unique index is read at any arity, a constraint-backed one only above arity 1
# (arity 1 is the field's `unique`), and a non-unique one only above arity 1 (that is `db_index`).
# The query text is asserted for the two predicates no synthetic row can exercise: the backing
# constraint must be joined on the index's OWN table and kind — a foreign key also records
# `conindid`, the PARENT's unique index — and `indnullsnotdistinct` must not be named at all, as
# it is PostgreSQL 15+ and the introspection floor is 9.6 (#1162).
# Mutation gate: drop the `(unique && !constraint)` arm and `ux_g` vanishes; drop the refusal line
# and all four refused indexes come back. (Since #29 `ix_desc` is read — a non-unique DESC index is a
# `Models.Index(fields = ["-c", "-d"])`; the #29 testset below covers the advanced shapes.)
# ─────────────────────────────────────────────────────────────────────────────
struct CompositeMockPg161 <: PormG.PormGPostgres end
const PG161_ROWS = Ref(DataFrame())
const PG161_SQL = Ref("")
# #1162: the reader asks the server version, to build its statement for it; answered and not recorded.
fetch(::CompositeMockPg161, sql::String; conn = nothing, params = nothing, ignore_tx::Bool = false) =
  sql == PormG.Migrations._PG_SERVER_VERSION_SQL ? DataFrame(v = [160000]) : (PG161_SQL[] = sql; PG161_ROWS[])

@testset "PostgreSQL: the composite reader reads three unique shapes and refuses four (#161)" begin
  rows = NamedTuple[]
  # One row per key column. Every flag defaults to the value a plain PormG-created index carries.
  add(idx, cols; unique = false, contype = missing, deferrable = missing, valid = true,
      include = false, nnd = false, opt = 0, tbl = "lap", payload = missing) =
    for c in cols
      push!(rows, (table_name = tbl, index_name = idx, is_unique = unique, contype = contype,
                   is_deferrable = deferrable, is_valid = valid, has_include = include, include_columns = payload,
                   nulls_not_distinct = nnd, column_name = c, opt = opt, idx_coll = 0,
                   col_coll = 0, opc_default = true, opc_name = "int4_ops", method = "btree",
                   has_reloptions = false, index_comment = missing,
                   is_expression = false, index_def = missing, predicate = missing))
    end
  add("ix_ba",   ["b", "a"])                                            # Index, declared order
  add("ix_solo", ["s"])                                                 # arity 1: db_index's
  add("ux_cd",   ["c", "d"]; unique = true)                             # bare CREATE UNIQUE INDEX
  add("ux_g",    ["g"];      unique = true)                             # one-field UniqueConstraint
  add("uq_fe",   ["f", "e"]; unique = true, contype = "u", deferrable = false)   # Django's UNIQUE (f, e)
  add("uq_h",    ["h"];      unique = true, contype = "u", deferrable = false)   # the field's `unique`
  add("ux_incl", ["c", "d"]; unique = true, include = true, payload = "[\"e\"]")   # INCLUDE on a UNIQUE: still refused
  add("ux_bad",  ["c", "d"]; unique = true, valid = false)              # failed CONCURRENTLY build
  add("uq_def",  ["c", "d"]; unique = true, contype = "u", deferrable = true)    # DEFERRABLE
  add("ux_nnd",  ["c", "d"]; unique = true, nnd = true)                 # NULLS NOT DISTINCT
  add("ix_desc", ["c", "d"]; opt = 3)                                   # DESC keys: read since #29
  # #934: a non-unique covering index is read, its payload in catalog order — at one key column
  # too, since the payload makes it advanced (the `db_index` CTE refuses `indnatts <> indnkeyatts`).
  add("ix_cov",  ["c", "d"]; include = true, payload = "[\"f\", \"e\"]")
  add("ix_cov1", ["c"];      include = true, payload = "[\"e\"]")
  add("ux_other", ["x", "y"]; unique = true, tbl = "pit")               # keyed by its own table
  PG161_ROWS[] = DataFrame(rows)

  out = Migrations._pg_composite_indexes(CompositeMockPg161())
  lap = Dict(lc.name => lc for lc in out["lap"])
  @test sort(collect(keys(lap))) == ["ix_ba", "ix_cov", "ix_cov1", "ix_desc", "uq_fe", "ux_cd", "ux_g"]
  @test lap["ix_desc"].descending == [true, true]
  @test (lap["ix_cov"].columns, lap["ix_cov"].include) == (["c", "d"], ["f", "e"])
  @test (lap["ix_cov1"].columns, lap["ix_cov1"].include) == (["c"], ["e"])
  @test Migrations.composite_is_advanced(lap["ix_cov1"]) && !Migrations.composite_is_owned(lap["ix_cov1"])   # unmarked: hand-made
  @test isempty(lap["ix_ba"].include)
  @test lap["ix_ba"].descending == [false, false] && lap["ix_ba"].method == "btree"
  @test (lap["ix_ba"].columns, lap["ix_ba"].unique, lap["ix_ba"].constraint) == (["b", "a"], false, false)
  @test (lap["ux_cd"].unique, lap["ux_cd"].constraint) == (true, false)
  @test (lap["ux_g"].columns, lap["ux_g"].unique) == (["g"], true)
  @test (lap["uq_fe"].columns, lap["uq_fe"].unique, lap["uq_fe"].constraint) == (["f", "e"], true, true)
  @test [lc.name for lc in out["pit"]] == ["ux_other"]

  # The query shape no synthetic row can reach (see the header).
  sql = PG161_SQL[]
  @test occursin("con.conindid = i.indexrelid AND con.conrelid = i.indrelid", sql)
  @test occursin("con.contype IN ('u', 'p', 'x')", sql)
  @test !occursin("indnullsnotdistinct", sql)
  @test occursin("pg_get_indexdef(i.indexrelid) LIKE '%NULLS NOT DISTINCT%'", sql)
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL: the composite reader reads the advanced shapes `Models.Index` declares (#29)
# A non-unique index may now carry another access method, a DESC member (`indoption = 3` — DESC
# implies NULLS FIRST) and a non-default operator class, read by name. A one-column index joins the
# composites only when it is advanced or carries the `pormg:index` marker: anything else of arity 1
# is `db_index`'s, and the `indexes` CTE refuses every advanced shape and every marked index, so no
# index has two owners. What stays refused is what a declaration cannot spell: a `NULLS` placement
# other than the direction's default, an extension's method, an operator class that is not a
# lower-case identifier, an advanced index with storage parameters, and a UNIQUE advanced one.
# Mutation gate: replace `(opt == 3 && !unique)` with `opt == 3` and `ux_desc` comes back; drop the
# `marker !== nothing` arm and `ix_marked_plain` vanishes.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: the composite reader reads the advanced shapes Models.Index declares (#29)" begin
  rows = NamedTuple[]
  add(idx, cols; unique = false, opt = 0, method = "btree", opc = "int4_ops", opc_default = true,
      reloptions = false, comment = missing) =
    for (k, c) in enumerate(cols)
      push!(rows, (table_name = "result", index_name = idx, is_unique = unique, contype = missing,
                   is_deferrable = missing, is_valid = true, has_include = false, include_columns = missing,
                   nulls_not_distinct = false, column_name = c, opt = opt isa Vector ? opt[k] : opt,
                   idx_coll = 0, col_coll = 0, opc_default = opc_default isa Vector ? opc_default[k] : opc_default,
                   opc_name = opc isa Vector ? opc[k] : opc, method = method, has_reloptions = reloptions,
                   index_comment = comment, is_expression = false, index_def = missing, predicate = missing))
    end
  # Read.
  add("ix_gin",          ["tags"]; method = "gin", opc = "jsonb_ops")                      # one column, GIN
  add("ix_gin_path",     ["tags"]; method = "gin", opc = "jsonb_path_ops", opc_default = false,
                                   comment = "a DBA note pormg:index")                     # marker mid-comment
  add("ix_desc_one",     ["points"]; opt = 3)                                              # one column, DESC
  add("ix_mixed",        ["raceid", "points"]; opt = [0, 3])                               # (raceid, points DESC)
  add("ix_pattern",      ["surname"]; opc = "varchar_pattern_ops", opc_default = false)    # an opclass
  add("ix_marked_plain", ["grid"]; comment = "pormg:index")                                # marked ⇒ composite
  add("ix_hashed",       ["laps"]; method = "hash", opc = "int4_ops", comment = "pormg:index:0123456789abcdef")
  # Refused.
  add("ix_plain_one",    ["position"])                                                     # db_index's
  add("ix_nulls_last",   ["points"]; opt = 1)                                              # DESC NULLS LAST
  add("ix_nulls_first",  ["points"]; opt = 2)                                              # ASC NULLS FIRST
  add("ix_bloom",        ["a", "b"]; method = "bloom")                                     # an extension's method
  add("ix_upper_opc",    ["surname"]; opc = "My_Ops", opc_default = false)                 # not declarable
  add("ix_gin_storage",  ["tags"]; method = "gin", reloptions = true)                      # WITH (fastupdate = off)
  add("ux_desc",         ["a", "b"]; unique = true, opt = 3)                               # UniqueConstraint has no direction
  add("ux_gin",          ["a"]; unique = true, method = "hash")
  add("ix_unmarked",     ["grid"]; comment = "pormg:indexes")                              # not the marker
  PG161_ROWS[] = DataFrame(rows)

  out = Dict(lc.name => lc for lc in Migrations._pg_composite_indexes(CompositeMockPg161())["result"])
  @test sort(collect(keys(out))) ==
        ["ix_desc_one", "ix_gin", "ix_gin_path", "ix_hashed", "ix_marked_plain", "ix_mixed", "ix_pattern"]

  @test (out["ix_gin"].method, out["ix_gin"].opclass_default, out["ix_gin"].marker) == ("gin", [true], nothing)
  @test out["ix_gin_path"].opclasses == ["jsonb_path_ops"] && out["ix_gin_path"].opclass_default == [false]
  @test out["ix_gin_path"].marker == "pormg:index"
  @test out["ix_gin_path"].comment == "a DBA note pormg:index"          # kept whole, for adoption
  @test out["ix_desc_one"].descending == [true]
  @test out["ix_mixed"].descending == [false, true]
  @test out["ix_pattern"].opclasses == ["varchar_pattern_ops"]
  @test out["ix_marked_plain"].marker == "pormg:index" && !Migrations.composite_is_advanced(out["ix_marked_plain"])
  @test out["ix_hashed"].marker == "pormg:index:0123456789abcdef"     # #29's second half, already owned

  # Ownership: an advanced index is PormG's only when it carries the marker.
  @test !Migrations.composite_is_owned(out["ix_gin"])
  @test Migrations.composite_is_owned(out["ix_gin_path"])
  @test Migrations.composite_is_owned(out["ix_mixed"]) == false
  @test Migrations.composite_is_owned(out["ix_marked_plain"])          # plain: the models file owns it

  # The query: the b-tree filter is gone from the composite reader, the marker predicate is in it,
  # and the one-column `db_index` CTE keeps its b-tree filter AND gains the unmarked one.
  sql = PG161_SQL[]
  @test !occursin("am.amname = 'btree'", sql)
  @test occursin(Migrations._PG_MARKED_INDEX, sql)
  @test occursin("obj_description(i.indexrelid, 'pg_class') AS index_comment", sql)
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL: the composite reader reads expression and partial indexes as text (#29 part 2)
# An expression member (`attnum = 0`, so no column name) or an explicit COLLATE makes the whole index
# a TEXT one: its members are the element texts split out of `pg_get_indexdef(oid, 0, true)`, with a
# `,` inside a literal splitting nothing. A partial index over plain columns keeps its columns and
# carries `pg_get_expr(indpred)` as its condition. A NULLS placement is part of a text
# member's words, so it makes the index a text one too (`expressions = ("grid NULLS FIRST",)`). A UNIQUE partial or functional
# index is read too since #934 (UniqueConstraint declares both; until then they were the refused
# rows), while a unique one over a DESC column stays unread, and so does a definition whose split
# disagrees with the key-column count. The query admits the shapes at arity 1 and keeps the db_index
# CTE's `indpred IS NULL`.
# Mutation gate: make `_index_definition_elements` return `nothing` and every text index vanishes
# (`ix_lower` first); drop the count check and `ix_misread` is read with one member.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: the composite reader reads expression and partial indexes as text (#29 part 2)" begin
  rows = NamedTuple[]
  add(idx, cols; tbl = "driver", unique = false, opt = 0, method = "btree", expr = false, coll = (0, 0),
      def = missing, pred = missing, comment = missing) =
    for (k, c) in enumerate(cols)
      e = expr isa Vector ? expr[k] : expr
      cc = coll isa Vector ? coll[k] : coll
      push!(rows, (table_name = tbl, index_name = idx, is_unique = unique, contype = missing,
                   is_deferrable = missing, is_valid = true, has_include = false, include_columns = missing, nulls_not_distinct = false,
                   column_name = e ? missing : c, opt = opt isa Vector ? opt[k] : opt,
                   idx_coll = cc[1], col_coll = e ? missing : cc[2], opc_default = true,
                   opc_name = "text_ops", method = method, has_reloptions = false, index_comment = comment,
                   is_expression = e, index_def = def, predicate = pred))
    end
  # Read.
  add("ix_lower", ["?"]; expr = true, coll = (100, 0),
      def = "CREATE INDEX ix_lower ON public.driver USING btree (lower(surname::text))")
  add("ix_coll", ["surname"]; coll = (950, 100),
      def = "CREATE INDEX ix_coll ON public.driver USING btree (surname COLLATE \"C\")")
  add("ix_literal", ["?", "dob"]; expr = [true, false], coll = (100, 0),
      def = "CREATE INDEX ix_literal ON public.driver USING btree (replace(surname::text, ',', ''::text), dob)")
  add("ix_gin_text", ["?"]; method = "gin", expr = true, coll = (100, 0),
      comment = "pormg:index:0123456789abcdef",
      def = "CREATE INDEX ix_gin_text ON public.driver USING gin (to_tsvector('simple'::regconfig, forename::text))")
  add("ix_nulls_text", ["?"]; expr = true, opt = 1, coll = (100, 0),
      def = "CREATE INDEX ix_nulls_text ON public.driver USING btree (lower(surname::text) DESC NULLS LAST)")
  add("ix_part", ["raceid", "points"]; tbl = "result", opt = [0, 3], pred = "\"position\" IS NOT NULL",
      def = "CREATE INDEX ix_part ON public.result USING btree (raceid, points DESC) WHERE \"position\" IS NOT NULL")
  add("ix_part_one", ["raceid"]; tbl = "result", pred = "grid > 0",
      def = "CREATE INDEX ix_part_one ON public.result USING btree (raceid) WHERE grid > 0")
  # A NULLS placement on a plain column is words a text member carries (`expressions = ("… NULLS LAST",)`).
  add("ix_part_nulls", ["raceid", "points"]; tbl = "result", opt = [0, 1], pred = "grid > 0",
      def = "CREATE INDEX ix_part_nulls ON public.result USING btree (raceid, points DESC NULLS LAST) WHERE grid > 0")
  add("ix_nulls_first", ["grid"]; tbl = "result", opt = 2,
      def = "CREATE INDEX ix_nulls_first ON public.result USING btree (grid NULLS FIRST)")
  # Read since #934: a unique partial and a unique functional index are `UniqueConstraint(condition =
  # …)` / `UniqueConstraint(expressions = …)`. They were the refused rows until then.
  add("ux_part", ["raceid", "driverid"]; tbl = "result", unique = true, pred = "grid > 0",
      def = "CREATE UNIQUE INDEX ux_part ON public.result USING btree (raceid, driverid) WHERE grid > 0")
  add("ux_lower", ["?"]; unique = true, expr = true, coll = (100, 0),
      def = "CREATE UNIQUE INDEX ux_lower ON public.driver USING btree (lower(surname::text))")
  # Refused.
  add("ix_misread", ["?", "dob"]; expr = [true, false], coll = (100, 0),
      def = "CREATE INDEX ix_misread ON public.driver USING btree (lower(surname::text))")
  # A UNIQUE partial index over a DESC column: `UniqueConstraint(fields = …)` has no direction.
  add("ux_desc_part", ["raceid"]; tbl = "result", unique = true, opt = 3, pred = "grid > 0",
      def = "CREATE UNIQUE INDEX ux_desc_part ON public.result USING btree (raceid DESC) WHERE grid > 0")
  PG161_ROWS[] = DataFrame(rows)

  out = Migrations._pg_composite_indexes(CompositeMockPg161())
  driver = Dict(lc.name => lc for lc in out["driver"])
  result = Dict(lc.name => lc for lc in out["result"])
  @test sort(collect(keys(driver))) == ["ix_coll", "ix_gin_text", "ix_literal", "ix_lower", "ix_nulls_text", "ux_lower"]
  @test sort(collect(keys(result))) == ["ix_nulls_first", "ix_part", "ix_part_nulls", "ix_part_one", "ux_part"]
  @test driver["ux_lower"].unique && driver["ux_lower"].expressions == ["lower(surname::text)"]
  @test result["ux_part"].unique && result["ux_part"].columns == ["raceid", "driverid"] &&
        result["ux_part"].condition == "grid > 0"

  @test driver["ix_lower"].expressions == ["lower(surname::text)"] && isempty(driver["ix_lower"].columns)
  @test driver["ix_coll"].expressions == ["surname COLLATE \"C\""]
  @test driver["ix_literal"].expressions == ["replace(surname::text, ',', ''::text)", "dob"]
  @test driver["ix_gin_text"].method == "gin"
  @test driver["ix_gin_text"].expressions == ["to_tsvector('simple'::regconfig, forename::text)"]
  @test driver["ix_gin_text"].marker == "pormg:index:0123456789abcdef"
  @test driver["ix_nulls_text"].expressions == ["lower(surname::text) DESC NULLS LAST"]
  @test (result["ix_part"].columns, result["ix_part"].descending) == (["raceid", "points"], [false, true])
  @test result["ix_part"].condition == "\"position\" IS NOT NULL" && isempty(result["ix_part"].expressions)
  @test result["ix_part_one"].condition == "grid > 0"
  @test (result["ix_part_nulls"].expressions, result["ix_part_nulls"].condition) ==
        (["raceid", "points DESC NULLS LAST"], "grid > 0")
  @test result["ix_nulls_first"].expressions == ["grid NULLS FIRST"]

  # Hand-made unless marked.
  @test !Migrations.composite_is_owned(driver["ix_lower"])
  @test !Migrations.composite_is_owned(result["ix_part"])
  @test Migrations.composite_is_owned(driver["ix_gin_text"])

  # The query admits them at arity 1, and the db_index CTE still refuses a partial index.
  sql = PG161_SQL[]
  @test occursin("OR i.indexprs IS NOT NULL OR i.indpred IS NOT NULL", sql)
  @test occursin("pg_get_expr(i.indpred, i.indrelid, true) AS predicate", sql)
  @test !occursin("AND i.indpred IS NULL\n      AND (i.indisunique", sql)
end

@testset "the pormg:index marker pattern means the same thing in Julia and in PostgreSQL (#29)" begin
  re = PormG.INDEX_MARKER_RE
  @test occursin(re, "pormg:index")
  @test occursin(re, "kept by the DBA pormg:index")
  @test occursin(re, "pormg:index:0123456789abcdef")
  @test !occursin(re, "pormg:indexes")
  @test !occursin(re, "pormg:index:0123")            # a short hash is not the reserved form
  @test !occursin(re, "pormg:index_x")
  @test !occursin(re, "xpormg:index")              # bounded on the left too — found in review
  @test !occursin(re, "my:pormg:index")
  @test occursin(re, "(pormg:index)")
  # Only the subset PostgreSQL's ARE engine shares with PCRE: a non-capturing group, a negative
  # look-ahead and a negative look-behind (9.6+), nothing PCRE-only (`\\K`, possessive quantifiers,
  # named groups). The live half runs both predicates in test_importers_introspection.jl (#29).
  @test !occursin(r"\\K|\(\?P?<[A-Za-z]|\+\+|\*\+", re.pattern)
  # The `db_index` CTE carries the complement, COALESCEd so an index without a comment still reads.
  @test occursin("COALESCE(obj_description(i.indexrelid, 'pg_class'), '') !~", Migrations._PG_UNMARKED_INDEX)
end

# ─────────────────────────────────────────────────────────────────────────────
# The pormg:check marker is bounded on both sides, like pormg:index (#934)
# #909's review gave `INDEX_MARKER_RE` a look-behind; `CHECK_MARKER_RE` (#742) had neither boundary,
# so `xpormg:check:<hash>` in a DBA's comment — or a 17-digit hash — read as PormG's own, and only the
# marker stands between a hand-made CHECK and a planned DROP.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the pormg:check marker pattern is bounded on both sides (#934)" begin
  re = PormG.CHECK_MARKER_RE
  h = PormG.check_marker("laps >= 0")                    # `pormg:check:` + 16 hex digits
  @test occursin(re, h)
  @test occursin(re, "FIA's lap rule $(h)")              # the adoption form: the DBA's note, a space, the marker
  @test occursin(re, "($(h))")
  @test !occursin(re, "x" * h)                           # no leading boundary before #934
  @test !occursin(re, "my:" * h)
  @test !occursin(re, h * "0")                           # a 17th hex digit is not the reserved form
  @test !occursin(re, h * "_x")
  # The same PostgreSQL/PCRE subset as the index marker: `_PG_UNMARKED_CHECK` interpolates it into SQL.
  @test !occursin(r"\\K|\(\?P?<[A-Za-z]|\+\+|\*\+", re.pattern)
  @test occursin(re.pattern, Migrations._PG_UNMARKED_CHECK)
  # The SQLite reader embeds it after `/*\s*`; the boundary changes nothing for the comment PormG writes.
  @test Migrations._sqlite_check_clause_marker("CHECK (laps >= 0 /* $(h) */)") == h
  @test Migrations._sqlite_check_clause_marker("CHECK (laps >= 0 /* x$(h) */)") === nothing
  @test Migrations._sqlite_check_clause_marker("CHECK (laps >= 0 /* $(h)0 */)") === nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# `convertSQLToModel(sql)` is the live reader over a scratch file
# The regex reader it replaced never read `unique` and wrote a non-canonical `to_table`; running the
# statement in a throwaway SQLite file and reading THAT closes both gaps by construction. The
# "no double-quoted table name" refusal is unchanged (`test_error_taxonomy.jl` pins its type).
# ─────────────────────────────────────────────────────────────────────────────
@testset "convertSQLToModel(sql) is the live reader over a scratch file, unique included (#522)" begin
  m = convertSQLToModel("""CREATE TABLE "kit" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "code" TEXT(8) UNIQUE NOT NULL, "n" INTEGER DEFAULT 3);""")
  @test m.name == "kit"
  @test m.fields["code"] isa Models.sCharField && m.fields["code"].max_length == 8
  @test m.fields["code"].unique          # the regex reader never populated this; the live one does
  @test m.fields["n"].default == 3
  @test_throws PormG.InvalidMigrationError convertSQLToModel("CREATE TABLE kit (id INTEGER)")
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite: relations PormG cannot own are never read, so never dropped (#730)
# `sqlite_master` lists an FTS5 or R*Tree virtual table — and every SHADOW table its module keeps
# its data in — as `type = 'table'`. No model declares them, so `makemigrations` planned a
# `Drop table` for each (six for one FTS5 index), and the destructive guard then blocked every
# migration on that database. The readers now enumerate `_sqlite_user_table_names`, which leaves
# out what `pragma_table_list` labels `virtual` / `shadow`. A view was never read; it is pinned too.
# Mutation gate: put the bare `sqlite_master` query back in `_sqlite_user_table_names` and every
# assertion after the precondition fails — the two virtual tables and their eight shadows come
# back, and the plan carries a `Drop table` for each.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite: virtual tables, their shadow tables and views are not read, so not dropped (#730)" begin
  mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "own730.sqlite"); pool_size = 1)
    try
      driver = Models.Model("driver"; id = Models.IDField(), surname = Models.CharField(max_length = 50))
      _create_from_plan!(pool, driver)
      # What an app adds by hand beside its models: a full-text index over a model's column, a
      # spatial index, and a view. None of them has, or could have, a model.
      fetch(pool, "CREATE VIRTUAL TABLE driver_fts USING fts5(surname)")
      fetch(pool, "CREATE VIRTUAL TABLE pit_box USING rtree(id, min_x, max_x)")
      fetch(pool, "CREATE VIEW driver_names AS SELECT surname FROM driver")

      # Precondition — the catalog the old reader scanned really lists them as tables. Without it a
      # SQLite build lacking fts5 or rtree would make every assertion below pass vacuously.
      raw = String.((fetch(pool, "SELECT name FROM sqlite_master WHERE type = 'table'") |> DataFrame).name)
      @test "driver_fts" in raw && "driver_fts_data" in raw && "driver_fts_config" in raw
      @test "pit_box" in raw && "pit_box_node" in raw && "pit_box_rowid" in raw

      # The shared enumeration, then each reader built on it. `read_live_schema` is called with NO
      # `include_table`: naming the tables to read is exactly the filter that would hide the bug.
      @test _sqlite_user_table_names(pool) == ["driver"]
      live = read_live_schema(pool)
      @test [t.name for t in live] == ["driver"]
      @test [m.name for m in convert_schema_to_models(pool)] == ["driver"]     # inspectdb
      @test _get_live_table_names(pool) == ["driver"]                            # status()'s drift probe

      # THE user-visible assertion: an up-to-date `driver` plus an FTS index plans nothing.
      plan = get_migration_plan(live, _schema522(driver), pool, _settings522(); interactive = false)
      @test all(isempty, values(plan))
    finally
      # Release the SQLite handle so mktempdir can delete the temp DB on Windows (WAL keeps it open).
      close_pool!(pool)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite: shadow tables SQLite cannot confirm are skipped by its own naming rule, loudly (#730)
# `pragma_table_list` labels a table `shadow` only when the virtual table's MODULE is registered on
# the connection and claims the suffix, so an extension an app loads on its own connection only
# (sqlite-vec, SpatiaLite) leaves its shadow tables reading as plain tables — the #730 symptom
# again. Simulated here by renaming the FTS5 module in the stored DDL and reopening. For such a
# virtual table, and below 3.37 where `pragma_table_list` does not exist, the `<vtab>_` namespace is
# skipped and a warning names every table skipped. With the module registered the rule never fires,
# so a user table named `driver_fts_notes` beside a working FTS5 index is still read.
# A registered `driver_fts_title` sits beside `driver_fts` on purpose: its confirmed shadows share
# `driver_fts_`'s prefix and must vouch only for the longest name they extend.
# Mutation gate: drop the `guessed` exclusion and the shadow tables come back in both unconfirmed
# cases; stop vouching at all and `driver_fts_notes` vanishes, with a warning, while the module is
# registered; let a shadow vouch for ANY prefix it extends and `driver_fts`'s shadows come back once
# its module is gone.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite: shadow tables SQLite cannot confirm are skipped by its naming rule, loudly (#730)" begin
  mktempdir() do dir
    path = joinpath(dir, "shadow730.sqlite")
    skipped = (:warn, r"Introspection skips these tables")
    pool = SQLiteConnectionPool(path; pool_size = 1)
    try
      fetch(pool, "CREATE TABLE driver (id INTEGER PRIMARY KEY, surname TEXT)")
      fetch(pool, "CREATE VIRTUAL TABLE driver_fts USING fts5(surname)")
      # A second FTS5 index whose NAME extends the first's. It stays registered throughout, and its
      # confirmed shadows (`driver_fts_title_data`, …) sit inside `driver_fts_`'s namespace — they
      # must not vouch for `driver_fts` once that one's module is gone.
      fetch(pool, "CREATE VIRTUAL TABLE driver_fts_title USING fts5(surname)")
      # A user table inside the virtual table's namespace — the one shape the naming rule costs.
      fetch(pool, "CREATE TABLE driver_fts_notes (id INTEGER PRIMARY KEY, note TEXT)")

      # Module registered: SQLite confirms the five shadows itself, nothing is guessed, no warning,
      # and the user table is read.
      @test (@test_logs min_level = Logging.Warn _sqlite_user_table_names(pool)) == ["driver", "driver_fts_notes"]

      # Below 3.37 (no `pragma_table_list`): the virtual table is still known from its stored DDL, and
      # the naming rule skips its whole namespace — the user table included, which the warning names.
      @test (@test_logs skipped _sqlite_user_table_names(pool; sqlite_version = 3_036_000)) == ["driver"]

      # Unregister the module: rename it in the stored DDL, then reopen so SQLite re-reads the schema.
      fetch(pool, "PRAGMA writable_schema = ON")
      fetch(pool, "UPDATE sqlite_master SET sql = replace(sql, 'fts5', 'pormg_absent_module') WHERE name = 'driver_fts'")
      fetch(pool, "PRAGMA writable_schema = OFF")
    finally
      close_pool!(pool)
    end
    pool = SQLiteConnectionPool(path; pool_size = 1)
    try
      # Precondition — SQLite now reports the shadows as plain tables. Without this, a SQLite that
      # still confirmed them would make the assertions below pass on the confirmed path.
      labels = Dict(String(r.name) => String(r.type) for r in
                    eachrow(fetch(pool, "SELECT name, type FROM pragma_table_list WHERE schema = 'main'") |> DataFrame))
      @test (labels["driver_fts"], labels["driver_fts_data"], labels["driver_fts_config"]) == ("virtual", "table", "table")
      @test labels["driver_fts_title_data"] == "shadow"    # the longer-named index is still confirmed

      @test (@test_logs skipped _sqlite_user_table_names(pool)) == ["driver"]
      @test [t.name for t in (@test_logs skipped read_live_schema(pool))] == ["driver"]
    finally
      close_pool!(pool)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL: every query that enumerates live tables carries the ownership filter (#730)
# `relkind = 'r'` admitted a partition (the partitioned parent is `'p'`, but each partition is
# `'r'`) and a table an extension owns (PostGIS's `spatial_ref_sys`), so `makemigrations` planned a
# `DROP TABLE` for each. One fragment, `_pg_ownable_table_filter`, now closes both, and this pins
# that all three enumerations interpolate it — the schema dump, the composite-index reader, and
# `status()`'s drift probe — since CI runs no PostgreSQL. The live half, a real partition and a real
# extension member, is `test/integration/test_importers_introspection.jl`.
# Mutation gate: drop the interpolation from any one of the three queries and the `all` fails; drop
# either clause from the constant and its own assertion fails.
# ─────────────────────────────────────────────────────────────────────────────
struct OwnershipMockPg730 <: PormG.PormGPostgres end
const PG730_SQL = String[]
# #1032: the schema reader asks the server version first (the introspection floor, #1146); answered here
# and not recorded, so the captured statements are the schema reads alone.
fetch(::OwnershipMockPg730, sql::String; conn = nothing, params = nothing, ignore_tx::Bool = false) =
  sql == PormG.Migrations._PG_SERVER_VERSION_SQL ? DataFrame(v = [160000]) :
  (push!(PG730_SQL, sql); DataFrame())

@testset "PostgreSQL: every live-table enumeration carries the ownership filter (#730)" begin
  empty!(PG730_SQL)
  # An empty dump warns "No tables found in the database" — expected from a mock that returns nothing.
  with_logger(NullLogger()) do
    Migrations.get_database_schema(OwnershipMockPg730())
  end
  Migrations._pg_composite_indexes(OwnershipMockPg730())
  _get_live_table_names(OwnershipMockPg730())
  @test length(PG730_SQL) == 3
  @test all(sql -> occursin(_pg_ownable_table_filter(160000), sql), PG730_SQL)
  # What the filter has to say, clause by clause.
  @test occursin("NOT c.relispartition", _pg_ownable_table_filter(160000))
  @test occursin(r"NOT EXISTS \(SELECT 1 FROM pg_depend dep\s+WHERE dep\.classid = 'pg_class'::regclass AND dep\.objid = c\.oid\s+AND dep\.deptype = 'e'\)",
                 _pg_ownable_table_filter(160000))
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL: the one-column `db_index` reader carries the composite reader's filters (#847)
# The dump's `indexes` CTE filtered only primary/unique/partial/arity, so a hand-made one-column GIN,
# hash, DESC, opclass, collated, invalid, INCLUDE or EXCLUDE index read as `db_index`, and a model that
# did not declare one planned a destructive `DROP INDEX` — for `EXCLUDE`, one PostgreSQL then refused.
# `attnum = ANY(indkey)` also marked an `INCLUDE` payload column as indexed. CI runs no PostgreSQL, so
# this pins each predicate in the SQL text; the live half, one index per shape on a real server, is
# `test/integration/test_importers_introspection.jl`.
# Mutation gate: delete any one predicate from the CTE and its assertion fails.
# ─────────────────────────────────────────────────────────────────────────────
struct IndexCteMockPg847 <: PormG.PormGPostgres end
const PG847_SQL = String[]
# #1032: the schema reader asks the server version first (the introspection floor, #1146); answered here
# and not recorded, so the captured statements are the schema reads alone.
fetch(::IndexCteMockPg847, sql::String; conn = nothing, params = nothing, ignore_tx::Bool = false) =
  sql == PormG.Migrations._PG_SERVER_VERSION_SQL ? DataFrame(v = [160000]) :
  (push!(PG847_SQL, sql); DataFrame())

@testset "PostgreSQL: the one-column index reader refuses what PormG cannot re-emit (#847)" begin
  empty!(PG847_SQL)
  with_logger(NullLogger()) do                 # an empty dump warns "No tables found"
    Migrations.get_database_schema(IndexCteMockPg847())
  end
  dump_sql = only(PG847_SQL)
  # Just the `indexes` CTE: the dump's other CTEs legitimately still use `ANY(…indkey)` (the primary
  # key) and must not satisfy or fail an assertion meant for this one.
  m = match(r"\bindexes AS \((.*?)\n\s*\),\s*\n\s*non_negative_checks AS"s, dump_sql)
  @test m !== nothing
  cte = String(m.captures[1])
  # The pre-existing filters stay.
  for p in ("NOT i.indisprimary", "NOT i.indisunique", "i.indpred IS NULL", "i.indnkeyatts = 1")
    @test occursin(p, cte)
  end
  # Whole-index refusals, as in `_pg_composite_indexes`.
  @test occursin("JOIN pg_am am ON am.oid = c.relam", cte)
  @test occursin("am.amname = 'btree'", cte)                 # GIN / GiST / hash
  @test occursin("NOT i.indisexclusion", cte)                # a one-column EXCLUDE constraint
  @test occursin("i.indisvalid", cte)                        # a failed CREATE INDEX CONCURRENTLY
  @test occursin("i.indnatts = i.indnkeyatts", cte)          # an INCLUDE clause
  # Key columns only, in index order, and never `ANY(indkey)` — which read INCLUDE payload as indexed.
  @test occursin("unnest(i.indkey::int2[]) WITH ORDINALITY AS k(attnum, ord)", cte)
  @test occursin("ON k.ord <= i.indnkeyatts", cte)
  @test occursin("a.attnum = k.attnum", cte)
  @test !occursin("ANY(i.indkey)", cte)
  # Per-column refusals, through the 0-based `[k.ord - 1]` subscripts the composite reader measured.
  @test occursin("(i.indoption::int2[])[k.ord - 1] = 0", cte)                    # DESC / NULLS FIRST
  @test occursin("pg_opclass oc ON oc.oid = (i.indclass::oid[])[k.ord - 1]", cte)
  @test occursin("oc.opcdefault", cte)                                           # varchar_pattern_ops
  @test occursin("(i.indcollation::oid[])[k.ord - 1] IN (0, a.attcollation)", cte)  # COLLATE "C"
  # #29: an index carrying the `pormg:index` marker is the composite reader's, whatever its shape —
  # without this a marked one-column index would have two owners.
  @test occursin(Migrations._PG_UNMARKED_INDEX, cte)
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL: PormG's non-negative CHECK is recognised by its exact clause, reader and dropper alike (#731)
# The `non_negative_checks` CTE matched `pg_get_constraintdef … LIKE '%>= 0%'` and
# `get_constraints_checks` matched `check_clause ILIKE '%>= 0%'`, so a user's
# `CHECK (grid >= 0 AND grid <= 30)` — or `CHECK (price >= 0.5)` — read as the one a
# `PositiveIntegerField` renders, and the planner could propose dropping it. Both now interpolate
# ONE predicate, `_PG_NON_NEGATIVE_CHECK_MATCH`: the constraint text must equal what PostgreSQL
# deparses `CHECK ("col" >= 0)` to, the same exactness the SQLite reader's anchored regex has.
# The live half (a real range check read, a real PormG check still matched) is
# `test/integration/test_importers_introspection.jl`.
# Mutation gate: put `LIKE '%>= 0%'` back in either query and its assertion fails.
# ─────────────────────────────────────────────────────────────────────────────
struct NonNegSqlMockPg731 <: PormG.PormGPostgres end
const PG731_CALLS = Tuple{String, Any}[]
# #1032: the schema reader asks the server version first (the introspection floor, #1146); answered here
# and not recorded, so the captured statements are the schema reads alone.
fetch(::NonNegSqlMockPg731, sql::String; conn = nothing, params = nothing, ignore_tx::Bool = false) =
  sql == PormG.Migrations._PG_SERVER_VERSION_SQL ? DataFrame(v = [160000]) :
  (push!(PG731_CALLS, (sql, params)); DataFrame())

@testset "PostgreSQL: PormG's >= 0 CHECK is matched by its exact clause, in the reader and the dropper (#731)" begin
  # The predicate is the deparsed form of `Dialect._non_negative_check_clause`: PostgreSQL
  # re-parenthesises the expression and quotes the column only when it must — which is exactly
  # what `quote_ident` does, since both call the same quoting routine.
  @test _PG_NON_NEGATIVE_CHECK_MATCH ==
        "pg_get_constraintdef(con.oid) = 'CHECK ((' || quote_ident(a.attname) || ' >= 0))'"
  @test occursin("\"col\" >= 0", Dialect._non_negative_check_clause("col"))   # what PormG writes

  empty!(PG731_CALLS)
  with_logger(NullLogger()) do                 # an empty dump warns "No tables found"
    Migrations.get_database_schema(NonNegSqlMockPg731())
  end
  @test Migrations.get_constraints_checks(NonNegSqlMockPg731(), "lap_times", "grid") == String[]
  (dump_sql, _), (drop_sql, _) = PG731_CALLS
  for sql in (dump_sql, drop_sql)
    @test occursin(_PG_NON_NEGATIVE_CHECK_MATCH, sql)
    @test !occursin(">= 0%", sql)              # neither substring spelling survives
  end
  # The dropper is scoped the way the DDL it feeds is: one column, and the table an unqualified
  # name resolves to — the first schema on the search path that holds it.
  @test occursin("array_length(con.conkey, 1) = 1", drop_sql)
  @test occursin("n.nspname = ANY(current_schemas(false))", drop_sql)
  @test occursin("ORDER BY array_position(current_schemas(false), n.nspname)", drop_sql)
  # #752: pinned to the table the unqualified ALTER binds to, not merely the first schema that holds a
  # matching CHECK — a same-named table earlier on the search path with no CHECK would otherwise lose.
  @test occursin("con.conrelid = to_regclass(quote_ident(\$1))", drop_sql)
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL: the get_constraints_* lookups bind the names they are given (#731)
# `get_constraints_checks`, `get_constraints_pk` and `get_sequence_name` spliced the table and
# column into single-quoted literals, so a quote in a name broke the query and the family broke
# the parameterized-queries-only rule. Every one now sends `$1`/`$2`, and the names travel in
# `params`. `get_constraints_unique` / `_byte_length_check` / `_fk` / `_index` already did.
# Mutation gate: interpolate the name back into any one query and its `!occursin` fails; drop the
# `kcu` table join or the search-path order from `pk` / `unique` and the last loop fails.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PostgreSQL: the get_constraints_* lookups bind table and column, never splice them (#731)" begin
  table, column = "o'connor_laps", "o'grid"   # a quote a spliced literal cannot survive
  # Each lookup with its own empty answer: the two CHECK droppers return every name (#752), so theirs
  # is `String[]`; the single-name lookups still answer `nothing`.
  lookups = ((Migrations.get_constraints_checks, String[]), (Migrations.get_constraints_pk, nothing),
             (Migrations.get_sequence_name, nothing), (Migrations.get_constraints_unique, nothing),
             (Migrations.get_constraints_byte_length_checks, String[]))
  for (lookup, empty_answer) in lookups
    empty!(PG731_CALLS)
    answer = lookup(NonNegSqlMockPg731(), table, column)
    @test (nameof(lookup), answer isa typeof(empty_answer) && isequal(answer, empty_answer)) == (nameof(lookup), true)
    sql, params = only(PG731_CALLS)
    @test (nameof(lookup), occursin("\$1", sql) && occursin("\$2", sql)) == (nameof(lookup), true)
    @test (nameof(lookup), occursin("o'", sql)) == (nameof(lookup), false)
    @test (nameof(lookup), collect(params)) == (nameof(lookup), [table, column])
  end
  # The two `information_schema` lookups join `kcu` on the TABLE as well — a foreign key elsewhere
  # may share the constraint's name (#498) — and, like `get_constraints_checks`, put the first schema
  # on the search path first, the one an unqualified `ALTER TABLE` binds to.
  for lookup in (Migrations.get_constraints_pk, Migrations.get_constraints_unique)
    empty!(PG731_CALLS)
    lookup(NonNegSqlMockPg731(), table, column)
    sql, _ = only(PG731_CALLS)
    @test (nameof(lookup), occursin("AND tc.table_name = kcu.table_name", sql)) == (nameof(lookup), true)
    @test (nameof(lookup), occursin("ORDER BY array_position(current_schemas(false), tc.table_schema::name)", sql)) ==
          (nameof(lookup), true)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The planner acts on whatever the reader says about a CHECK — which is why the misread mattered (#731)
# Hermetic, over the PostgreSQL row decoder. A declared `IntegerField` against a live column the
# reader marks with PormG's `>= 0` check plans a `DROP CONSTRAINT` of the name `get_constraints_checks`
# returns — the user's range check, before the fix. Against the same column read correctly (no
# PormG check) it plans nothing. This pins the planner's half of the contract; it passes before the
# fix too, and the SQL assertions above are the ones that fail on the old reader.
# ─────────────────────────────────────────────────────────────────────────────
struct NonNegPlanMockPg731 <: PormG.PormGPostgres end
PormG.get_constraints_checks(::NonNegPlanMockPg731, t::String, f::String) = f == "grid" ? ["lap_times_grid_range"] : String[]
fetch(::NonNegPlanMockPg731, sql::String; conn = nothing, params = nothing, ignore_tx::Bool = false) = DataFrame()

@testset "an IntegerField column converges unless the reader claims PormG's >= 0 check on it (#731)" begin
  laps = Models.Model("lap_times"; id = Models.IDField(), grid = Models.IntegerField())
  live(non_negative) = _pg_live_table(_row522(table_name = "lap_times",
    columns = [_col522("id", "bigint"; notnull = true, identity = "d"),
               _col522("grid", "integer"; notnull = true, non_negative_check = non_negative)],
    primary_keys = ["id"]))
  plan(non_negative) = get_migration_plan(LiveTable[live(non_negative)], _schema522(laps),
                                          NonNegPlanMockPg731(), _settings522(); interactive = false)

  # The fixed reader's view of a user range check: no PormG check, nothing to do.
  @test all(isempty, values(plan(false)))
  # The old reader's view: PormG's check "found", so the planner drops the constraint it names.
  stmts = join(values(plan(true)[:lap_times]), "\n")
  @test occursin("DROP CONSTRAINT \"lap_times_grid_range\"", stmts)
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite parity: only PormG's exact `CHECK ("col" >= 0)` reads as the non-negative check (#731)
# The SQLite reader already matched the rendered clause with an anchored regex; the PostgreSQL
# reader did not, so the same schema read differently on each engine. Pinned here so the engines
# stay aligned: a range check, a fractional bound and a zero-padded literal read as nothing, and
# PormG's own clause — in any of the four identifier spellings an adopted schema might use — reads.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite parity: a user range check on an integer is not PormG's >= 0 check (#731)" begin
  checks = _sqlite_column_checks("""CREATE TABLE "lap_times" (
    "grid"  INTEGER CHECK (grid >= 0 AND grid <= 30),
    "price" INTEGER CHECK (price >= 0.5),
    "lap"   INTEGER CHECK (lap >= 05),
    "pos"   INTEGER CHECK ("pos" >= 0),
    "Mixed" INTEGER CHECK ([Mixed] >= 0))""")
  @test !haskey(checks, "grid") && !haskey(checks, "price") && !haskey(checks, "lap")
  @test checks["pos"] == CheckKind[NonNegativeCheck()]
  @test checks["mixed"] == CheckKind[NonNegativeCheck()]    # keys are lower-cased (#531)
end

# ─────────────────────────────────────────────────────────────────────────────
# PostgreSQL: PormG's byte-length CHECK is recognised by its exact clause, reader and dropper alike (#747)
# #731's twin, on the other CHECK PormG writes. The `byte_length_checks` CTE matched
# `LIKE '%octet_length%' AND ~ '<= [0-9]+'` and `get_constraints_byte_length_checks` matched the
# same through `ILIKE`, so a user's `CHECK (octet_length(photo) <= 1048576 AND octet_length(photo)
# > 0)` on a `BinaryField()` read as `BinaryField(max_length = 1048576)`'s bound, and the planner
# dropped it. Both now interpolate ONE predicate, `_PG_BYTE_LENGTH_CHECK_MATCH`: the constraint text
# must equal PormG's deparsed clause rebuilt around its own trailing bound. The live half (the
# deparsed texts, a user bound kept, PormG's still matched and replaced) is
# `test/integration/test_importers_introspection.jl`.
# Mutation gate: put the `LIKE` pair back in the CTE, or the old `information_schema` query back in
# the dropper, and its assertions below fail.
# ─────────────────────────────────────────────────────────────────────────────
struct ByteLenSqlMockPg747 <: PormG.PormGPostgres end
const PG747_CALLS = Tuple{String, Any}[]
# #1032: the schema reader asks the server version first (the introspection floor, #1146); answered here
# and not recorded, so the captured statements are the schema reads alone.
fetch(::ByteLenSqlMockPg747, sql::String; conn = nothing, params = nothing, ignore_tx::Bool = false) =
  sql == PormG.Migrations._PG_SERVER_VERSION_SQL ? DataFrame(v = [160000]) :
  (push!(PG747_CALLS, (sql, params)); DataFrame())

@testset "PostgreSQL: PormG's octet_length CHECK is matched by its exact clause, in the reader and the dropper (#747)" begin
  # What PormG writes, and the predicate that recognises its deparsed form: PostgreSQL hands
  # `CHECK (octet_length("col") <= 4)` back as `CHECK ((octet_length(col) <= 4))`, the column quoted
  # by `quote_ident`'s rule. The bound is the digits before the closing `))` — anchored at the end,
  # because a quoted column name may itself contain `<=` — and the whole text must equal the rebuild.
  @test Dialect._byte_length_check_clause("col", 4, PG522) == "CHECK (octet_length(\"col\") <= 4)"
  @test _PG_BYTE_LENGTH_CHECK_BOUND == "substring(pg_get_constraintdef(con.oid) from '<= ([0-9]+)[)][)]\$')"
  @test _PG_BYTE_LENGTH_CHECK_MATCH ==
        "pg_get_constraintdef(con.oid) = 'CHECK ((octet_length(' || quote_ident(a.attname) || ') <= ' || " *
        _PG_BYTE_LENGTH_CHECK_BOUND * " || '))'"

  empty!(PG747_CALLS)
  with_logger(NullLogger()) do                 # an empty dump warns "No tables found"
    Migrations.get_database_schema(ByteLenSqlMockPg747())
  end
  @test Migrations.get_constraints_byte_length_checks(ByteLenSqlMockPg747(), "drivers", "photo") == String[]
  (dump_sql, _), (drop_sql, _) = PG747_CALLS
  for sql in (dump_sql, drop_sql)
    @test occursin(_PG_BYTE_LENGTH_CHECK_MATCH, sql)
    @test !occursin("octet_length%", sql)      # neither the `LIKE` nor the `ILIKE` spelling survives
  end
  # The reader takes the bound it reports from the same anchored extraction the match rebuilds with.
  @test occursin("min($(_PG_BYTE_LENGTH_CHECK_BOUND)::bigint) AS byte_limit", dump_sql)
  # The dropper is scoped like `get_constraints_checks`, from the same query: one column, and the
  # table an unqualified name resolves to — the first schema on the search path that holds it.
  @test occursin("FROM pg_constraint con", drop_sql)
  @test occursin("array_length(con.conkey, 1) = 1", drop_sql)
  @test occursin("n.nspname = ANY(current_schemas(false))", drop_sql)
  @test occursin("ORDER BY array_position(current_schemas(false), n.nspname)", drop_sql)
  # #752: pinned to the table the unqualified ALTER binds to, not merely the first schema that holds a
  # matching CHECK — a same-named table earlier on the search path with no CHECK would otherwise lose.
  @test occursin("con.conrelid = to_regclass(quote_ident(\$1))", drop_sql)
  # The two droppers are the same query but for the predicate — neither one matches the other's CHECK.
  empty!(PG747_CALLS)
  Migrations.get_constraints_checks(ByteLenSqlMockPg747(), "drivers", "photo")
  nn_sql, _ = only(PG747_CALLS)
  @test replace(nn_sql, _PG_NON_NEGATIVE_CHECK_MATCH => _PG_BYTE_LENGTH_CHECK_MATCH) == drop_sql
  @test !occursin(_PG_BYTE_LENGTH_CHECK_MATCH, nn_sql) && !occursin(_PG_NON_NEGATIVE_CHECK_MATCH, drop_sql)
end

# ─────────────────────────────────────────────────────────────────────────────
# The planner drops whatever byte bound the reader claims — which is why the misread mattered (#747)
# Hermetic, over the PostgreSQL row decoder. A declared `BinaryField()` against a `bytea` column the
# reader credits with a 1 MiB bound plans a `DROP CONSTRAINT` of the name
# `get_constraints_byte_length_checks` returns — the user's compound check, before the fix. Against
# the same column read correctly (no PormG bound) it plans nothing. This pins the planner's half of
# the contract; it passes before the fix too, and the SQL assertions above fail on the old reader.
# ─────────────────────────────────────────────────────────────────────────────
struct ByteLenPlanMockPg747 <: PormG.PormGPostgres end
PormG.get_constraints_byte_length_checks(::ByteLenPlanMockPg747, t::String, f::String) =
  f == "photo" ? ["drivers_photo_user_bound"] : String[]
fetch(::ByteLenPlanMockPg747, sql::String; conn = nothing, params = nothing, ignore_tx::Bool = false) = DataFrame()

@testset "an unbounded BinaryField column converges unless the reader claims a byte bound on it (#747)" begin
  drivers = Models.Model("drivers"; id = Models.IDField(), photo = Models.BinaryField())
  live(byte_limit) = _pg_live_table(_row522(table_name = "drivers",
    columns = [_col522("id", "bigint"; notnull = true, identity = "d"),
               _col522("photo", "bytea"; notnull = true, byte_limit = byte_limit)],
    primary_keys = ["id"]))
  plan(byte_limit) = get_migration_plan(LiveTable[live(byte_limit)], _schema522(drivers),
                                        ByteLenPlanMockPg747(), _settings522(); interactive = false)

  # The fixed reader's view of the user's compound check: no PormG bound, nothing to do.
  @test all(isempty, values(plan(nothing)))
  # The old reader's view: a 1 MiB bound "found", so the planner drops the constraint it names.
  stmts = join(values(plan(1_048_576)[:drivers]), "\n")
  @test occursin("DROP CONSTRAINT \"drivers_photo_user_bound\"", stmts)
end

# ─────────────────────────────────────────────────────────────────────────────
# SQLite parity: only PormG's exact `CHECK (length("col") <= n)` reads as the byte bound (#747)
# The SQLite reader already matched the rendered clause with an anchored regex; the PostgreSQL reader
# did not, so the same schema read differently on each engine. Pinned here so the engines stay
# aligned: the compound bound #747 names reads as nothing, and PormG's own clause reads its bound.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite parity: a user compound bound on a BLOB is not PormG's byte-length check (#747)" begin
  checks = _sqlite_column_checks("""CREATE TABLE "drivers" (
    "photo" BLOB CHECK (length(photo) <= 1048576 AND length(photo) > 0),
    "thumb" BLOB CHECK (length("thumb") <= 4))""")
  @test !haskey(checks, "photo")
  @test checks["thumb"] == CheckKind[ByteLengthCheck(4)]
end

# ─────────────────────────────────────────────────────────────────────────────
# Both readers report the TIGHTEST of several PormG-form byte bounds (#752)
# PostgreSQL's reader collapses a doubled column with `min()`; SQLite's kept the first bound in DDL
# order, so `<= 8` then `<= 4` read as 8 — no plan against a declared 8 while the 4 rejected values
# the model allows. Now both read 4, the bound enforced, and a declared 8 plans the (rebuild) change.
# Mutation gate: put `findfirst` back in `_reader_checks` and the read-back and delta assertions fail.
# ─────────────────────────────────────────────────────────────────────────────
@testset "SQLite: a column with two PormG-form byte bounds reads as the tightest one (#752)" begin
  mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "bytes752.sqlite"); pool_size = 1)
    try
      # The looser bound comes first in the DDL, so the old first-match rule read it.
      fetch(pool, """CREATE TABLE "drivers" ("id" INTEGER PRIMARY KEY AUTOINCREMENT,
                                           "photo" BLOB CHECK (length("photo") <= 8) CHECK (length("photo") <= 4));""")
      col = only(read_live_schema(pool; include_table = ["drivers"])).columns["photo"]
      @test col.checks == CheckKind[ByteLengthCheck(4)]
      # A declared 8 is a change (the rebuild leaves one CHECK); a declared 4 is not.
      @test :checks in column_delta(Models.BinaryField(max_length = 8, null = true), col, pool; name = "photo").changed
      @test isempty(column_delta(Models.BinaryField(max_length = 4, null = true), col, pool; name = "photo").changed)
    finally
      close_pool!(pool)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# A byte bound above 1 GiB is left unread, on both engines (#751)
# No `BinaryField` can declare one (the constructor caps `max_length` at 1 GiB), so it is a fact no
# declaration can match — carried, it would be a permanent delta, and `field_from_spec` would build a
# field the constructor refuses. PostgreSQL never read one above 2147483647 (`'N'::bigint`); SQLite
# read it fine. Both now leave it to the database. A bound at the cap still reads.
# Mutation gate: drop the cap filter from `_reader_checks` and the SQLite and PostgreSQL columns read
# a bound, and `model_from_live` raises FieldValidationError.
# ─────────────────────────────────────────────────────────────────────────────
@testset "A byte bound above 1 GiB is left unread, on both engines (#751)" begin
  mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "bytes751.sqlite"); pool_size = 1)
    try
      fetch(pool, """CREATE TABLE "drivers" ("id" INTEGER PRIMARY KEY AUTOINCREMENT,
                                           "big" BLOB CHECK (length("big") <= 3000000000),
                                           "cap" BLOB CHECK (length("cap") <= 1073741824));""")
      table = only(read_live_schema(pool; include_table = ["drivers"]))
      @test isempty(table.columns["big"].checks)
      @test table.columns["cap"].checks == CheckKind[ByteLengthCheck(1_073_741_824)]
      # The column reads back as an unbounded field rather than one the constructor refuses.
      m = model_from_live(table, pool)
      @test m.fields["big"].max_length === nothing
      @test m.fields["cap"].max_length == 1_073_741_824
      # And an unbounded declaration converges against it.
      @test isempty(column_delta(Models.BinaryField(null = true), table.columns["big"], pool; name = "big").changed)
    finally
      close_pool!(pool)
    end
  end

  # PostgreSQL: the digit form between the cap and 2147483647 reaches the decoder; it is left unread too.
  live = _pg_live_table(_row522(table_name = "drivers",
    columns = [_col522("id", "bigint"; notnull = true, identity = "d"),
               _col522("big", "bytea"; notnull = true, byte_limit = 1_500_000_000),
               _col522("cap", "bytea"; notnull = true, byte_limit = 1_073_741_824)],
    primary_keys = ["id"]))
  @test isempty(live.columns["big"].checks)
  @test live.columns["cap"].checks == CheckKind[ByteLengthCheck(1_073_741_824)]
end
