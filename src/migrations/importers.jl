# ==============================================================================
# IMPORTER UTILITIES
# High-level functions to import existing database schemas or Django models 
# into PormG model definitions.
# ==============================================================================

# ---
# Dialect Importers (SQLite / Postgres)
# ---

"""
    _plan_inspectdb_bindings!(models_array) -> Dict{String, String}

Pass 1 of an `inspectdb`-style import (#360): resolve every model's FINAL Julia binding **before** the
first model is rendered, then rewrite each `ForeignKey`/`OneToOneField` `.to` to the binding of the
model that owns its physical target table. Returns the physical table → binding map, which the caller
hands back to `Model_to_str` so the binding is derived exactly once.

This is the same move `_resolve_relation_targets!` already makes for the Django importer
(`field.to = target.binding`), which is why that path never had this bug.

Why a rewrite rather than a smarter resolver: a `.to` string is dereferenced by **binding lookup** in
seven places — `Models._resolve_target_model` plus six hand-rolled `getfield(mod, Symbol(field.to))`
sites (`querybuilder/build_joins.jl` 436/511/552, `querybuilder/ctes.jl` 185/349,
`querybuilder/execution.jl` 2056). Teaching one of them about physical tables leaves the other six
wrong; making `.to` correct at the source fixes all seven.

Why `to_table` has to exist at all: introspection knows the physical parent table, but `.to` is a
*binding*, and that derivation is lossy — `driver` and `Driver` both produce `Driver`, so the table
cannot be recovered from `.to` afterwards. The breadcrumb carries it across the gap.

The binding walk MUST match `Model_to_str`'s own: same seed
(`GENERATED_MODULE_RESERVED_BINDINGS`, what the generated file's boilerplate already imports), same
order (`models_array`, which the caller renders in sequence), same `_dedupe_taken` digit-suffix rule.
"""
function _plan_inspectdb_bindings!(models_array)::Dict{String, String}
  taken_bindings = Set{String}(GENERATED_MODULE_RESERVED_BINDINGS)
  binding_by_table = Dict{String, String}()
  for model in models_array
    binding = Models._dedupe_taken(Models._model_binding_name(String(model.name)), taken_bindings)
    push!(taken_bindings, binding)
    # Keyed on the PHYSICAL table, which is what `to_table` records. Table names are unique within a
    # schema, so this cannot overwrite — the collision this whole function exists for is two tables
    # arriving at one BINDING, which `_dedupe_taken` has already separated by the time we get here.
    binding_by_table[model_table_name(model)] = binding
  end

  for model in models_array
    for (field_name, field) in pairs(model.fields)
      field isa Models.sRelationalColumn || continue
      target_table = field.to_table
      # A hand-built model reaching an importer, or a relation introspection could not attribute to a
      # physical table. Nothing to improve on — leave the derived `.to` exactly as it was.
      target_table === nothing && continue
      binding = get(binding_by_table, target_table, nothing)
      if binding === nothing
        # The parent is not in this generated file — filtered out by `ignore_table`/`include_table`,
        # or in another schema. `.to` keeps its derived spelling, which is the pre-#360 behaviour:
        # it will not resolve, and `set_models` says so loudly.
        #
        # The SQLite case-spelling arm of that list is GONE since #390: a parent named in the
        # `REFERENCES` clause with a case `CREATE TABLE` did not use used to arrive here as an
        # unresolvable miss, because `to_table` carried the REFERENCES spelling. The reader now
        # resolves it against `sqlite_master` before the breadcrumb is set
        # (`Migrations._sqlite_canonical_table_name`), so such a key matches its imported model like
        # any other. Fixed at the source rather than by loosening this lookup — see below for why
        # loosening it was never an option.
        #
        # Deliberately NOT a case-insensitive fallback. "Exactly one case-insensitive candidate
        # among the IMPORTED models" is not the same question as "exactly one in the schema" — a
        # filter can hide the real target and leave a same-name-different-case sibling as the only
        # candidate, at which point this would silently bind the key to the WRONG table. Trading a
        # loud `ModelDefinitionError` for a silent wrong target is the exact defect class #360 is
        # about, so a miss stays a miss.
        @debug "inspectdb: foreign key target table is not among the imported models; leaving `.to` as derived" model=model.name field=field_name target_table=target_table
        continue
      end
      field.to = binding
    end
  end

  return binding_by_table
end

# What `_render_live_models` needs to know about the views beyond their models (#767).
struct _LiveViews
  untyped::Dict{String, Vector{String}}   # view ⇒ columns the database gives no type, in column order
  unreadable::Vector{String}              # "<view>: <error>", for a view that could not be described
end
_LiveViews() = _LiveViews(Dict{String, Vector{String}}(), String[])

# #767: what an `inspectdb` entry point writes — the tables, then, opt-in, the views, each
# `managed = false` (#741) and keyless: PormG reads a view, it never migrates one, and nothing in a
# view guarantees a key. Views go LAST and through the same binding pass as the tables, so a view
# whose binding collides with a table's is deduplicated by the same rule (#338/#360) rather than
# shadowing it.
function _live_import_models(conn, ignore_table::Vector{String},
                             include_table::Union{Vector{String}, Nothing}, include_views::Bool)
  tables = convert_schema_to_models(conn; ignore_table = ignore_table, include_table = include_table)
  include_views || return tables, _LiveViews()
  info = _LiveViews()
  live = read_live_views(conn; ignore_table = ignore_table, include_table = include_table,
                         unreadable = info.unreadable)
  views = PormGModel[Models._apply_managed!(model_from_live(v, conn), false) for v in live]
  for v in live
    info.untyped[v.name] = String[col for (col, spec) in v.columns
                                  if spec.type isa CUnsupported && isempty(strip(spec.raw))]
  end
  return PormGModel[tables; views], info
end

# The marker above a model generated from a view (#767): what it is, and the one thing a reader must
# do before writing through it. The key is never guessed — nothing in a view guarantees one, and a
# guessed key would hand back duplicate rows as if they were one.
_view_marker(view::AbstractString)::String =
  "# PormG: generated from the view '$(_one_line(view))' — managed = false, so migrations never " *
  "create, alter or drop it. A view has no primary key, so none is declared: reads work, but " *
  "writes that address rows by key (a filtered delete, bulk_update without match_on) need one — " *
  "mark a column that is unique in the view primary_key = true."

# SQLite declares no type for a view column computed by an expression (`SUM(points)`, `COUNT(*)`), so
# it is emitted as TextField — and a filter on it then binds text, which SQLite orders after every
# number: `points__@gt => 10` returns nothing. The type is not guessed; the reader is told.
_untyped_view_marker(view::AbstractString, cols::Vector{String})::String =
  "# PormG: the database reports no type for $(join(("'$(_one_line(c, 60))'" for c in cols), ", ")) " *
  "of the view '$(_one_line(view))' — SQLite gives none to a computed column — so " *
  "$(length(cols) == 1 ? "it is" : "they are") emitted as TextField. Declare the real field type " *
  "by hand: as a TextField, a filter compares the column as text."

# #338: one binding/name registry PER GENERATED FILE, shared across every model rendered into it —
# seeded with what the file's own boilerplate already imports, so a table literally named "models"
# collides too. Without this, two tables that render the same binding silently shadow one another.
# #360: pass 1 first — resolve every binding and rewrite each FK's `.to` to its target's FINAL
# binding, then render with the bindings pass 1 already decided (one derivation, no drift).
function _render_live_models(models_array::Vector{PormGModel}, views::_LiveViews)::Vector{Any}
  binding_by_table = _plan_inspectdb_bindings!(models_array)
  taken_bindings = Set{String}(GENERATED_MODULE_RESERVED_BINDINGS)
  taken_names = Set{String}()
  Instructions = Any[]
  for model in models_array
    table = model_table_name(model)
    rendered = Models.Model_to_str(model; name_is_physical_table=true, taken_bindings=taken_bindings,
                                   taken_names=taken_names, binding=binding_by_table[table])
    if haskey(views.untyped, table)
      untyped = views.untyped[table]
      rendered = _view_marker(table) * "\n" *
                 (isempty(untyped) ? "" : _untyped_view_marker(table, untyped) * "\n") * rendered
    end
    push!(Instructions, rendered)
  end
  for u in views.unreadable
    push!(Instructions, "# PormG: a view could not be read, so it is not imported — $(_one_line(u, 300))")
  end
  return Instructions
end

"""
    import_models_from_sqlite(db::String="db"; force_replace::Bool=false, ignore_schema=nothing, include_table=nothing, include_views::Bool=false, file::String="automatic_models.jl")

Import models from a SQLite database and generate a Julia file with model definitions.

# Arguments
- `db::String="db"`: The database key from the configuration (must resolve to a registered SQLite connection).
- `force_replace::Bool=false`: Whether to overwrite the file if it already exists.
- `ignore_schema::Union{Vector{String},Nothing}=nothing`: Table name prefixes to ignore. `nothing` is the
  connection's default list: `sqlite_ignore_schema`, less any `unignore_defaults:` entry. A vector
  replaces it. The connection's `ignore_tables:` and `register_ignore_tables!` are added either way.
- `include_table::Union{Vector{String},Nothing}=nothing`: When set, only these tables are imported.
- `include_views::Bool=false`: Also write each view as a `managed = false` model, after the tables
  (#767). A view has no primary key and none is guessed, so the model is keyless and carries a
  `# PormG:` marker saying so. `include_table` and `ignore_schema` filter views by name too.
- `file::String="automatic_models.jl"`: The output filename for the generated models.
  Its name without `.jl` becomes the module's name, so it must be a Julia identifier
  (`f1_models.jl`, not `f1-models.jl`) and not a name the file imports (`Models`, `CASCADE`, …);
  otherwise the call raises `ModelDefinitionError` and writes no models file (#1486).

# Description
Symmetric with [`import_models_from_postgres`](@ref): the database **key** resolves to its settings
via `Configuration.get_settings`, the output directory comes from that connection's `db_def_folder`,
and the connection object is taken from the same settings — so the key and its settings can never
drift apart. A missing/unregistered key raises a clear `ArgumentError` from `get_settings` (no silent
`MODEL_PATH` fallback); a key bound to a non-SQLite connection is rejected explicitly.

# Example
```julia
using PormG

# Load the SQLite configuration
PormG.Configuration.load("db_sl")

# Import models from the database
PormG.Migrations.import_models_from_sqlite("db_sl")
```
"""
function import_models_from_sqlite(db::String = "db";
                                  force_replace::Bool=false,
                                  ignore_schema::Union{Vector{String}, Nothing} = nothing,
                                  include_table::Union{Vector{String}, Nothing} = nothing,
                                  include_views::Bool = false,
                                  file::String="automatic_models.jl")

  # Resolve the connection from its config key (mirrors import_models_from_postgres):
  # a missing/unregistered key throws a clear ArgumentError from get_settings, and the
  # output folder comes from the resolved connection's settings — never a hardcoded path.
  settings = Configuration.get_settings(db)
  # #683: the output folder is `db_def_folder`, which a `register_connection` entry only labels.
  Configuration._require_folder_backed(settings, "import_models_from_sqlite")
  conn = settings.connections
  conn isa PormGSQLite || throw(BackendCapabilityError(
    "Connection '$(db)' is not a SQLite connection (got $(typeof(conn))). Use import_models_from_postgres for " *
    "PostgreSQL, import_models_from_mysql for MySQL."))
  model_path = settings.db_def_folder

  # check if file already exists
  if isfile(joinpath(model_path, file)) && !force_replace
    @warn("The file '$(joinpath(model_path, file))' already exists, use force_replace=true to replace it")
    return nothing
  elseif !ispath(model_path)
    mkpath(model_path)
  end

  # Convert the database schema to models
  # #818: `nothing` is the connection's default list — the built-in one less its `unignore_defaults:`.
  base = something(ignore_schema, _backend_ignore_tables(conn, settings))
  models_array, views = _live_import_models(conn, _with_connection_ignores(base, settings), include_table, include_views)

  if isempty(models_array)
    @warn("No tables found in the database to import.")
    return nothing
  end

  Instructions = _render_live_models(models_array, views)

  generate_models_from_db(file, Instructions, settings; path=model_path)

  @info(_emsg("\e[32mSuccessfully imported $(length(models_array)) models from the database.\e[0m"))
  @info("The models have been saved to '$(joinpath(model_path, file))'.")

  return nothing
end

"""
    import_models_from_postgres(db::String; force_replace::Bool=false, ignore_table=nothing, include_table=nothing, include_views::Bool=false, file::String="automatic_models.jl")

Import models from a PostgreSQL database and generate a Julia file with model definitions.

# Arguments
- `db::String`: The database key from the configuration.
- `force_replace::Bool=false`: Whether to overwrite the file if it already exists.
- `ignore_table::Union{Vector{String},Nothing}=nothing`: Table name prefixes to ignore. `nothing` is the
  connection's default list: `postgres_ignore_table`, less any `unignore_defaults:` entry (#818). A
  vector replaces it. The connection's `ignore_tables:` and `register_ignore_tables!` are added either way.
- `include_table::Union{Vector{String},Nothing}=nothing`: When set, only these tables are imported.
- `include_views::Bool=false`: Also write each view and materialized view as a `managed = false`
  model, after the tables (#767). A view has no primary key and none is guessed, so the model is
  keyless and carries a `# PormG:` marker saying so. `include_table` and `ignore_table` filter views
  by name too.
- `file::String="automatic_models.jl"`: The output filename for the generated models.
  Its name without `.jl` becomes the module's name, so it must be a Julia identifier
  (`f1_models.jl`, not `f1-models.jl`) and not a name the file imports (`Models`, `CASCADE`, …);
  otherwise the call raises `ModelDefinitionError` and writes no models file (#1486).

# Description
This function retrieves the database schema from PostgreSQL, converts each table to a PormG model,
and generates a Julia module file containing all the model definitions. The generated file can be
directly included in your project to work with the database tables.

# Example
```julia
using PormG

# Load the database configuration
PormG.Configuration.load("db")

# Import models from the database
PormG.Migrations.import_models_from_postgres("db")

# Or with options
PormG.Migrations.import_models_from_postgres("db", force_replace=true, file="my_models.jl")
```
"""
function import_models_from_postgres(db::String;
  force_replace::Bool=false, 
  ignore_table::Union{Vector{String}, Nothing} = nothing,
  include_table::Union{Vector{String}, Nothing} = nothing,
  include_views::Bool = false,
  file::String="automatic_models.jl",
  config::Dict{String,Settings} = config)
  
  settings = Configuration.get_settings(db)
  Configuration._require_folder_backed(settings, "import_models_from_postgres")
  conn = settings.connections
  model_path = settings.db_def_folder
  
  # Check if the models file already exists
  if isfile(joinpath(model_path, file)) && !force_replace
      @warn("The file '$(joinpath(model_path, file))' already exists, use force_replace=true to replace it")
      return nothing
  end
  
  
  # Convert the database schema to models
  # #818: `nothing` is the connection's default list — the built-in one less its `unignore_defaults:`.
  base = something(ignore_table, _backend_ignore_tables(conn, settings))
  models_array, views = _live_import_models(conn, _with_connection_ignores(base, settings), include_table, include_views)

  if isempty(models_array)
      @warn("No tables found in the database to import.")
      return nothing
  end

  Instructions = _render_live_models(models_array, views)
  
  # Generate the models file
  generate_models_from_db(file, Instructions, settings, path=model_path)
  
  @info(_emsg("\e[32mSuccessfully imported $(length(models_array)) models from the database.\e[0m"))
  @info("The models have been saved to '$(joinpath(model_path, file))'.")
  
  return nothing
end

function import_models_from_postgres(;db::PormGPostgres = connection(), 
                                  settings::PormGSettings,
                                  force_replace::Bool=false, 
                                  ignore_table::Union{Vector{String}, Nothing} = nothing,
                                  include_table::Union{Vector{String}, Nothing} = nothing,
                                  include_views::Bool = false,
                                  file::String="automatic_models.jl")

  Configuration._require_folder_backed(settings, "import_models_from_postgres")
  model_path = settings.db_def_folder
  
  # Check if the models file already exists
  if isfile(joinpath(model_path, file)) && !force_replace
      @warn("The file '$(joinpath(model_path, file))' already exists, use force_replace=true to replace it")
      return nothing
  end
    
  # Convert the database schema to models
  # #818: `nothing` is the connection's default list — the built-in one less its `unignore_defaults:`.
  base = something(ignore_table, _backend_ignore_tables(db, settings))
  models_array, views = _live_import_models(db, _with_connection_ignores(base, settings), include_table, include_views)

  if isempty(models_array)
      @warn("No tables found in the database to import.")
      return nothing
  end

  Instructions = _render_live_models(models_array, views)
  
  # Generate the models file
  generate_models_from_db(file, Instructions, settings, path=model_path)
  
  @info(_emsg("\e[32mSuccessfully imported $(length(models_array)) models from the database.\e[0m"))
  @info("The models have been saved to '$(joinpath(model_path, file))'.")

  return nothing
end

"""
    import_models_from_mysql(db::String = "db"; force_replace::Bool = false, ignore_table = nothing, include_table = nothing, include_views::Bool = false, file::String = "automatic_models.jl")

`inspectdb` for MySQL (#1130 phase 4c): read the tables of the connection `db` names, a MySQL one, and write
a models file for them, as `import_models_from_postgres` and `import_models_from_sqlite` do for theirs.

# Keyword Arguments
- `force_replace`: overwrite an existing models file. Without it an existing file is kept, with a warning.
- `ignore_table`: tables to leave out; `nothing` is the connection's default list (MySQL's own tables, and the
  connection's `ignore_tables:`).
- `include_table`: read only these tables.
- `include_views`: also write each view, as an unmanaged model with no key.
- `file`: the file name, in the connection's folder.
  Its name without `.jl` becomes the module's name, so it must be a Julia identifier
  (`f1_models.jl`, not `f1-models.jl`) and not a name the file imports (`Models`, `CASCADE`, …);
  otherwise the call raises `ModelDefinitionError` and writes no models file (#1486).

A column reads as the field whose values it holds: a type MySQL has that PormG does not write as itself (an
integer's display width, any `datetime(n)` or `time(n)`, a `timestamp`, `text`) reads as that field, and one
whose values differ (an `unsigned` integer, `enum`, `char(n)`, `float`) is emitted as a `TextField` with a
warning, which the next `makemigrations` retypes. MySQL's re-printed SQL — a CHECK's condition, a functional
index's expressions, an expression default — is written without its backticks and introducers; what it
cannot be written as (a reserved-word column, a backslash in a literal) is left out, with a warning.

# Examples
```julia
PormG.Configuration.load("db_my")
PormG.Migrations.import_models_from_mysql("db_my"; include_views = true)
```
"""
function import_models_from_mysql(db::String = "db";
                                  force_replace::Bool = false,
                                  ignore_table::Union{Vector{String}, Nothing} = nothing,
                                  include_table::Union{Vector{String}, Nothing} = nothing,
                                  include_views::Bool = false,
                                  file::String = "automatic_models.jl")
  settings = Configuration.get_settings(db)
  Configuration._require_folder_backed(settings, "import_models_from_mysql")
  conn = settings.connections
  conn isa PormGMySQL || throw(BackendCapabilityError(
    "Connection '$(db)' is not a MySQL connection (got $(typeof(conn))). Use import_models_from_postgres for " *
    "PostgreSQL, import_models_from_sqlite for SQLite."))
  model_path = settings.db_def_folder
  if isfile(joinpath(model_path, file)) && !force_replace
    @warn("The file '$(joinpath(model_path, file))' already exists, use force_replace=true to replace it")
    return nothing
  elseif !ispath(model_path)
    mkpath(model_path)
  end
  base = something(ignore_table, _backend_ignore_tables(conn, settings))
  models_array, views = _live_import_models(conn, _with_connection_ignores(base, settings), include_table, include_views)
  if isempty(models_array)
    @warn("No tables found in the database to import.")
    return nothing
  end
  generate_models_from_db(file, _render_live_models(models_array, views), settings; path = model_path)
  @info(_emsg("\e[32mSuccessfully imported $(length(models_array)) models from the database.\e[0m"))
  @info("The models have been saved to '$(joinpath(model_path, file))'.")
  return nothing
end

# ---
# Django Importer
# ---

"""
    django_to_string(path::String) -> Union{String, Nothing}

Read a Django `models.py` and return its text, ready for [`import_models_from_django`](@ref).

A missing file logs a warning and returns `nothing` rather than throwing.

Until #340 this also rewrote every apostrophe to a double quote so the line-based parser saw one
string delimiter. That was a blunt global `replace`: it broke any apostrophe inside a value (a
`help_text` reading `Don't` became `Don` + stray quote + `t`) and rewrote single-quoted Python
docstring delimiters as well. The scanner below tracks both delimiters, and both triple-quoted
forms, natively — so the text is now handed over verbatim.

```julia
django_to_string("/home/user/models.py") |> import_models_from_django
```
"""
function django_to_string(path::String)
  # check if db/models/automatic_models.jl exists
  if !isfile(path)
    @warn("The file $(path) does not exists")
    return
  end

  # Read the file. Line-ending normalization is owned by `_py_logical_lines`, which has to do it
  # anyway for source handed over as content rather than as a path; this is only so the string
  # this function *returns* is already in the canonical form callers see elsewhere.
  return replace(read(path, String), "\r\n" => "\n")
end

# ── Python source scanner (#340) ────────────────────────────────────────────────────────────────
# Fields used to be matched with a per-LINE regex that required `= models.X(...)` to open AND close
# on one physical line. A definition wrapped across lines — ordinary Django formatting, and what
# `black` produces — matched nothing, and there was no `else` branch, so it was dropped in silence:
#
#     created_by = models.ForeignKey(
#         settings.AUTH_USER_MODEL, on_delete=models.SET_NULL, null=True, blank=True
#     )
#
# Everything below exists so that a field is a *logical statement* instead — text accumulated until
# bracket depth returns to zero outside any string.
#
# ONE scanner backs all of it. `split_field_options` and `_balanced_group` used to carry their own
# partial copies that tracked `(`/`)` only, with no `[`/`{` and no backslash escapes — which is why
# `choices=[("A","a"), ("B","b")], max_length=1` split at the comma BETWEEN the two tuples.

"""
    _PyScan

Character-level state for reading Python source: bracket `depth` outside strings, the active
string delimiter `delim` (`'\\0'` when not in a string), whether that string is `triple`-quoted,
whether the previous character was an escaping backslash, and whether the literal carries a `r`/`R`
prefix.

`raw` exists for `_py_logical_lines`, which asks it **twice** about the same backslash-newline pair
(#501). A non-raw literal treats the pair as Python's line continuation, denoting nothing, so it is
folded away; a raw literal has no line continuation, so both characters are content — the fold is
skipped **and** the newline must not end the statement.

Neither reading fails safe, which is why it is tracked rather than guessed. A missed `r` folds a raw
literal *and* lets the newline terminate the statement — at bracket depth zero that closes the
enclosing class, dropping every field declared after it, silently. A false `r` makes the pair
content and merges what follows into that statement. Both failure modes cost a whole field or more,
so the prefix test is deliberately narrow: at most Python's two prefix letters, and only at a token
boundary (see [`_has_raw_prefix`](@ref)).

`delim` rather than the obvious `quote`: `quote` is a Julia keyword, so `quote::Char` in a struct
body opens a `quote ... end` block and silently swallows the rest of the file.
"""
mutable struct _PyScan
  depth::Int
  delim::Char
  triple::Bool
  escaped::Bool
  raw::Bool
end
_PyScan() = _PyScan(0, '\0', false, false, false)

_in_string(st::_PyScan)::Bool = st.delim != '\0'

# True when `s` holds `n` consecutive `c` starting at index `i` — how `"` is told from `"""`.
function _run_of(s::AbstractString, i::Int, c::Char, n::Int)::Bool
  idx = i
  for _ in 1:n
    (idx > lastindex(s) || s[idx] != c) && return false
    idx = nextind(s, idx)
  end
  return true
end

function _skip(s::AbstractString, i::Int, n::Int)::Int
  for _ in 1:n
    i = nextind(s, i)
  end
  return i
end

# Does the literal whose opening quote sits at `i` carry a RAW prefix? Python allows at most two
# prefix letters (`rb`, `Rb`, `br`, `fr`, plus the single `f`/`u`/`b`/`r` forms), immediately before
# the quote and preceded by something that is not part of an identifier.
#
# The boundary test is checked once, AFTER the whole prefix run — not per letter, which would
# reject `rb'…'` by reading the `r` as an identifier character in front of the `b`. It is what stops
# a malformed `char'x'` from being read as a raw literal.
function _has_raw_prefix(s::AbstractString, i::Int)::Bool
  found = false
  j = i
  for _ in 1:2                                  # Python allows at most two prefix letters
    j <= firstindex(s) && break                 # nothing before the run
    p = prevind(s, j)
    c = s[p]
    (c in ('r', 'R', 'b', 'B', 'u', 'U', 'f', 'F')) || break
    (c == 'r' || c == 'R') && (found = true)
    j = p
  end
  found || return false
  j <= firstindex(s) && return true             # the run starts the string: nothing can precede it
  prev = s[prevind(s, j)]
  return !(isletter(prev) || isdigit(prev) || prev == '_')
end

"""
    _py_step!(st, s, i) -> Int

Advance `st` past the token starting at index `i` of `s` and return the index of the next one.
A triple quote needs three characters of lookahead, so this consumes a *token* rather than a
character — callers must use the returned index instead of `nextind`.
"""
function _py_step!(st::_PyScan, s::AbstractString, i::Int)::Int
  c = s[i]

  if _in_string(st)
    if st.escaped
      st.escaped = false
    elseif c == '\\'
      st.escaped = true
    elseif c == st.delim
      if st.triple
        if _run_of(s, i, c, 3)
          st.delim = '\0'
          st.triple = false
          st.raw = false
          return _skip(s, i, 3)
        end
      else
        st.delim = '\0'
        st.raw = false
      end
    end
    return nextind(s, i)
  end

  if c == '"' || c == '\''
    st.triple = _run_of(s, i, c, 3)
    st.delim = c
    # Python's string prefixes sit immediately before the quote, at most two of them (`rb`, `Rb`,
    # `br`, `f`, `u`, …). Only `r`/`R` changes what a backslash MEANS, so only that is tracked.
    st.raw = _has_raw_prefix(s, i)
    return st.triple ? _skip(s, i, 3) : nextind(s, i)
  elseif c == '(' || c == '[' || c == '{'
    st.depth += 1
  elseif c == ')' || c == ']' || c == '}'
    # Clamped: a malformed source must not drive depth negative and make every later `depth == 0`
    # test read as "still nested", which would swallow the rest of the file into one statement.
    st.depth = max(0, st.depth - 1)
  end
  return nextind(s, i)
end

"""
    PyStmt

One logical Python statement: its `text` (comments stripped, continuation lines folded to a single
space — or to **nothing** where the continuation is inside a string literal, which is what Python's
own rule makes it denote), the `indent` of its first physical line in spaces (a tab counts as four),
and the 1-based `lineno` it started on. `lineno` is what lets a diagnostic point at a line the author
can open, and it counts physical lines whether or not their breaks survive into `text`.

`text` **may contain a real newline**, and a consumer that interpolates it has to say so. Two shapes
put one there: a triple-quoted literal, where every newline is content, and a raw literal continued
with a backslash, where the pair is content too. Diagnostics run it through [`_one_line`](@ref)
before interpolating, because a `# PormG:` marker carrying a newline would break the module it is
written into.
"""
struct PyStmt
  indent::Int
  text::String
  lineno::Int
end

"""
    _py_logical_lines(src) -> Vector{PyStmt}

Split Python source into logical statements.

A physical newline ends a statement only at bracket depth zero, with no trailing line-continuation
backslash, and outside any string that can legally contain one — so a wrapped
`models.ForeignKey(\\n … \\n)` arrives whole. Three kinds of string hold a newline rather than being
ended by it: a triple-quoted literal, where it is content; a **raw** literal, same (a raw literal has
no line continuation, so both the backslash and the newline are content); and any literal continued
with a backslash, where Python's own rule is that the pair denotes nothing and it is dropped (#501).

`#` starts a comment only *outside* a string. The regex this replaces stripped from the first `#`
unconditionally, so `default="#fff"` lost its value.
"""
function _py_logical_lines(src::AbstractString)::Vector{PyStmt}
  out = PyStmt[]
  # Normalized HERE rather than in `django_to_string`, because only the *path* branch of
  # `import_models_from_django` goes through that function — source handed over as content keeps its
  # `\r`, and a lone `\r` on an otherwise blank line used to read as a statement at indent 0, which
  # closed the enclosing class and discarded every field after it. Silently.
  src = replace(src, "\r\n" => "\n", "\r" => "\n")
  st = _PyScan()
  buf = IOBuffer()
  started = false        # the current statement has at least one significant character
  indent = 0             # indent of the started statement
  pending_indent = 0     # leading whitespace measured on the current physical line
  start_lineno = 1
  lineno = 1
  in_comment = false
  continued = false      # previous physical line ended with a backslash
  measuring = true       # still consuming this physical line's leading whitespace

  i = firstindex(src)
  stop = lastindex(src)
  while i <= stop
    c = src[i]

    if c == '\n'
      lineno += 1
      # A newline inside a triple-quoted string is content, not a terminator: fall through so the
      # scanner consumes it and the docstring stays one statement.
      #
      # A RAW string absorbs it only when an unescaped backslash precedes it (#501) — which is
      # exactly what `st.escaped` records at this point. That is CPython's rule, measured, not an
      # analogy with the triple-quoted case:
      #
      #     r'a\<newline>b'    legal, and denotes `a`, backslash, newline, `b` — a raw literal has
      #                        no line continuation, so the pair it would consume is content
      #     r'a<newline>b'     SyntaxError: unterminated string literal
      #     r'a\\<newline>b'   SyntaxError too — the backslash is escaped, so it continues nothing
      #
      # Absorbing EVERY newline in a raw string instead would be broader than Python: an
      # unterminated `x = r'abc` would merge the rest of the file into one statement rather than
      # degrading the way the identical non-raw shape already does.
      #
      # Terminating on the legal shape was how a raw default became two statements, the second at
      # indent 0, which closed the enclosing class and dropped every field after it with no warning
      # at all. Falling through also hands the newline to `_py_step!`, which clears `st.escaped` —
      # and that is what stops a trailing `r'tail\<newline>'` from swallowing its own closing quote
      # and merging the next field into this statement.
      if !(_in_string(st) && (st.triple || (st.raw && st.escaped)))
        in_comment = false
        if st.depth > 0 || continued
          started && print(buf, ' ')   # fold the break into a single separator
        elseif started
          _push_stmt!(out, indent, String(take!(buf)), start_lineno)
          started = false
        else
          take!(buf)
        end
        continued = false
        measuring = true
        pending_indent = 0
        i = nextind(src, i)
        continue
      end
    end

    if in_comment
      i = nextind(src, i)
      continue
    end

    if measuring && !_in_string(st)
      # Any whitespace counts as indentation, not as content. Matching only ' ' and '\t' let a
      # form feed (PEP 8's page separator) or a non-breaking space start an EMPTY statement at
      # indent 0 — which then closed the enclosing class, as `\r` did.
      if isspace(c)
        pending_indent += (c == '\t' ? 4 : 1)
        i = nextind(src, i)
        continue
      end
      measuring = false
    end

    if c == '#' && !_in_string(st)
      in_comment = true
      i = nextind(src, i)
      continue
    end

    # A line continuation INSIDE a string literal (#501). Python's `'line1\<newline>line2'` is the
    # single value `line1line2`: the backslash and the newline both denote nothing. Without this
    # branch the backslash reaches the buffer through `_py_step!` and the newline is then folded to
    # a space by the `st.depth > 0` arm above, storing `line1\ line2` — two characters that exist
    # neither in the source nor in the value it denotes. Worse, the result is a WELL-FORMED literal
    # (`\<space>` reads as an unknown escape), so `_py_quoted_literal` accepts it and the
    # "kept verbatim" report never fires: a silent wrong default, the one outcome this file exists
    # to prevent.
    #
    # Two further defects on the same lines go with it, both strictly worse than the filed one:
    #
    #   * `default='line1\<newline>'` — the newline arm below never hands its `\n` to `_py_step!`,
    #     so `st.escaped` (set at the backslash) survives and swallows the CLOSING QUOTE. The
    #     literal never terminates, `_in_string` stays true for the rest of the file, and the next
    #     field is merged into this statement and lost. Consuming both characters here means
    #     `escaped` is never set in the first place.
    #   * `HELP = 'line1\<newline>line2'` at bracket depth 0 split into TWO statements, the second
    #     at indent 0 — which closes the enclosing class, so every field declared after it was
    #     dropped without a word.
    #
    # `!st.escaped` keeps an escaped backslash (`'a\\` then a newline) out: that is data followed by
    # a real newline, not a continuation. `!st.raw` keeps raw literals out, where Python retains
    # both characters.
    if c == '\\' && _in_string(st) && !st.escaped && !st.raw
      j = nextind(src, i)
      if j <= stop && src[j] == '\n'
        lineno += 1               # the physical line still ended; diagnostics must keep pointing right
        i = nextind(src, j)
        continue                  # emit nothing, and do NOT touch `measuring`: the next line's
      end                         # leading whitespace is string CONTENT, not indentation
    end

    if c == '\\' && !_in_string(st)
      continued = true
      i = nextind(src, i)
      continue
    end

    if !started
      started = true
      indent = pending_indent
      start_lineno = lineno
    end

    j = _py_step!(st, src, i)
    print(buf, src[i:prevind(src, j)])
    i = j
  end

  started && _push_stmt!(out, indent, String(take!(buf)), start_lineno)

  # An unterminated string or unbalanced bracket makes every following line fold into the current
  # statement, so the rest of the file disappears into one unusable blob. The line-based parser used
  # to lose exactly one line; say so rather than let a truncated file look fully imported.
  if _in_string(st) || st.depth > 0
    @warn "import: Python source ends inside an unterminated string or unclosed bracket; statements after the opening point may have been merged and lost" open_brackets=st.depth in_string=_in_string(st)
  end
  return out
end

# Never record an empty statement: `_py_classes` closes a class on any statement indented no further
# than its header, so a blank entry at indent 0 would silently truncate the class it sits in.
function _push_stmt!(out::Vector{PyStmt}, indent::Int, text::AbstractString, lineno::Int)
  t = String(strip(text))
  isempty(t) || push!(out, PyStmt(indent, t, lineno))
  return out
end

"""
    PyClass

A `class` block recovered from Django source: its `name`, the raw text of its base list (`bases`),
its own direct statements (`body`), the statements of a nested `class Meta:` block, and any other
nested classes.

Nested bodies are held separately rather than inlined into `body`, which is what retires the
`inside_class` flag: that flag was set once and never reset, so a nested `class Status(TextChoices)`
and any module-level code following the last model both leaked into the previous model's content.

`methods` names the class's own `def`s, and only those — their bodies never reach `body`. A model
does not need them; a custom FIELD class does (#1041), because a `db_type` or `__init__` override
is what decides whether the field can be imported as its base type.
"""
struct PyClass
  name::String
  bases::String
  lineno::Int
  body::Vector{PyStmt}
  meta::Vector{PyStmt}
  nested::Vector{PyClass}
  methods::Vector{String}
end

const _CLASS_HEADER_RE = r"^class\s+(\w+)\s*(?:\((.*)\))?\s*:"
const _DEF_HEADER_RE = r"^(?:async\s+)?def\s+(\w+)"

"""
    _py_classes(stmts) -> Vector{PyClass}

Group logical statements into a class tree using indentation. A statement indented no further than
a class header closes that class, so nesting is derived from the source's own structure rather than
from a flag the caller has to remember to clear.
"""
function _py_classes(stmts::Vector{PyStmt})::Vector{PyClass}
  roots = PyClass[]
  # `nothing` marks a `def` body. A method's locals are not fields, and feeding them to the field
  # matcher is not merely noisy — a routine wrapped `cond = models.Q(\n … \n)` inside a queryset
  # helper resolved to `getfield(Models, :Q)` and aborted the ENTIRE import, taking every later
  # model with it. (The old line-based regex never matched the wrapped form, so this was a
  # regression introduced by making the parser see across lines.)
  stack = Tuple{Union{PyClass, Nothing}, Int}[]

  for s in stmts
    while !isempty(stack) && s.indent <= stack[end][2]
      pop!(stack)
    end
    inside_def = !isempty(stack) && stack[end][1] === nothing

    dm = match(_DEF_HEADER_RE, s.text)
    if dm !== nothing
      # A class's OWN method, never a function nested inside one of them.
      (!isempty(stack) && !inside_def) && push!(stack[end][1].methods, String(dm.captures[1]))
      push!(stack, (nothing, s.indent))
      continue
    end

    m = match(_CLASS_HEADER_RE, s.text)
    if m !== nothing
      if inside_def
        # A class declared inside a method is not importable; skip its whole body too.
        push!(stack, (nothing, s.indent))
        continue
      end
      cls = PyClass(String(m.captures[1]),
                    m.captures[2] === nothing ? "" : String(strip(m.captures[2])),
                    s.lineno, PyStmt[], PyStmt[], PyClass[], String[])
      parent = isempty(stack) ? nothing : stack[end][1]
      parent === nothing ? push!(roots, cls) : push!(parent.nested, cls)
      push!(stack, (cls, s.indent))
    elseif !isempty(stack) && !inside_def
      push!(stack[end][1].body, s)
    end
    # A statement at module level that is not a class header is ignored outright — this is where
    # the trailing `def`s, signal wiring and constants of a real models.py now go.
  end

  # Lift `class Meta:` out of `nested` so callers read Meta options from a block that is provably
  # the Meta block. `parse_meta_unique_together` used to `occursin` over the whole class body, which
  # also matched the word inside a docstring or a sibling nested class.
  for cls in roots
    _lift_meta!(cls)
  end
  return roots
end

function _lift_meta!(cls::PyClass)
  idx = findfirst(n -> n.name == "Meta", cls.nested)
  if idx !== nothing
    append!(cls.meta, cls.nested[idx].body)
    deleteat!(cls.nested, idx)
  end
  return cls
end

"""
    _PyImports

The module-level `from … import …` bindings of one `models.py`.

`names` maps a name as it appears in a base list to `(module path, origin name)`, so
`from core.models import TimeStampedModel as TSM` records
`"TSM" => ("core.models", "TimeStampedModel")`. `stars` holds the module paths of
`from … import *`, which binds names no parser can enumerate without reading that module.
`modules` maps a dotted name a plain `import` binds to the module it names (#1197):
`import racing.models` records `"racing.models" => "racing.models"`, and `import racing.models as rm`
records `"rm" => "racing.models"`. It is what a base written as a module path (`rm.Driver`,
`racing.models.Driver`) is resolved through.

Read for ONE purpose: deciding whether a base name this app does not define may resolve against
another app's class (#370). A name the module never imported is not in scope in Python either, so
resolving it across apps invents an inheritance edge the project does not have — and when the other
app's class is concrete, that edge is read as multi-table inheritance and costs a whole table.
"""
struct _PyImports
  names::Dict{String, Tuple{String, String}}
  stars::Vector{String}
  modules::Dict{String, String}
end

# `from <module> import <rest>`. The module may carry leading dots (a relative import) or be
# nothing but dots (`from . import models`), which is why it is `[.\w]+` and not a dotted name.
const _FROM_IMPORT_RE = r"^from\s+([.\w]+)\s+import\s+(.+)$"
# `import <module>[ as <name>][, …]`. Absolute only: Python has no relative plain import.
const _PLAIN_IMPORT_RE = r"^import\s+(.+)$"
const _DOTTED_NAME_RE = r"^[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*$"

"""
    _py_imports(stmts) -> _PyImports

The module-level `from … import …` and `import …` bindings of a parsed `models.py`.

Only `indent == 0` statements count: an import inside `if TYPE_CHECKING:` or a `try/except
ImportError` is not an unconditional module-level binding, and a base arriving that way is reported
as unresolved rather than guessed at.

A plain `import x.y [as z]` binds a MODULE, so the base it enables is written dotted
(`class Foo(x.y.Base)`, `class Foo(z.Base)`). It is recorded in `modules` under the name the base
list spells it with, which `_resolve_dotted` reads (#1197). Without an alias that name is the whole
path: `import racing.models` binds `racing`, and `racing.models` is reachable through it because the
statement imported that submodule. A deeper or shallower path is not recorded, because nothing here
knows what a package's `__init__.py` imports.
"""
function _py_imports(stmts::Vector{PyStmt})::_PyImports
  names = Dict{String, Tuple{String, String}}()
  stars = String[]
  modules = Dict{String, String}()
  for s in stmts
    s.indent == 0 || continue
    pm = match(_PLAIN_IMPORT_RE, s.text)
    if pm !== nothing
      for item in split(String(pm.captures[1]), ',')
        parts = split(strip(item), r"\s+as\s+")
        path = String(strip(parts[1]))
        occursin(_DOTTED_NAME_RE, path) || continue
        local_name = length(parts) > 1 ? String(strip(parts[end])) : path
        Base.isidentifier(local_name) || local_name == path || continue
        modules[local_name] = path                    # last binding wins, as for `names`
      end
      continue
    end
    m = match(_FROM_IMPORT_RE, s.text)
    m === nothing && continue
    mod = String(m.captures[1])
    rest = strip(String(m.captures[2]))
    # `_py_logical_lines` folds a wrapped `from m import (\n  A,\n  B,\n)` into ONE statement, so
    # the brackets arrive inline. Stripping them here is what makes the parenthesised form — the
    # spelling every formatter produces once the list is long — behave like the flat one.
    if startswith(rest, "(")
      rest = strip(rest[nextind(rest, firstindex(rest)):end])
      endswith(rest, ")") && (rest = strip(rest[firstindex(rest):prevind(rest, lastindex(rest))]))
    end
    if rest == "*"
      mod in stars || push!(stars, mod)
      continue
    end
    for item in split(rest, ',')
      t = strip(item)
      isempty(t) && continue                        # the trailing comma of a parenthesised list
      parts = split(t, r"\s+as\s+")
      origin = String(strip(parts[1]))
      local_name = length(parts) > 1 ? String(strip(parts[end])) : origin
      (isempty(origin) || isempty(local_name)) && continue
      # LAST binding wins, because that is what Python does: a second `from b import X` rebinds the
      # name the first bound. The opposite of the first-wins rule the class index uses, and
      # deliberately so — that rule is about PRECEDENCE between apps, this one about rebinding
      # inside one module.
      names[local_name] = (mod, origin)
    end
  end
  return _PyImports(names, stars, modules)
end

# A compound statement whose block runs conditionally or repeatedly. A name bound inside one is not
# a fixed binding: `if DEBUG: MAX_LEN = 20` may or may not have run when the class body is read.
# `match`/`case` are soft keywords — `match = 3` is an ordinary assignment — so those two count only
# as a block header ending in a colon.
const _PY_BLOCK_HEADER_RE = r"^(?:(?:if|elif|else|try|except|finally|while|(?:async\s+)?(?:for|with))\b|(?:match|case)\b.*:$)"
# `X += 1`, `X >>= 2`: an augmented assignment, read off the statement text because
# `_split_top_level_assign` refuses an `=` after `<`/`>` and leaves any other operator on the left.
const _PY_AUGMENTED_RE = r"^([A-Za-z_]\w*)\s*(?:\*\*|//|<<|>>|[-+*/%@&|^])="
const _PY_DEF_OR_CLASS_RE = r"^(?:async\s+def|def|class)\s+([A-Za-z_]\w*)"

# `text` split at every top-level `ch` — outside strings and brackets.
function _py_split_top(text::AbstractString, ch::Char)::Vector{String}
  out = String[]
  st = _PyScan()
  buf = IOBuffer()
  i = firstindex(text)
  while i <= lastindex(text)
    c = text[i]
    j = _py_step!(st, text, i)
    if c == ch && st.depth == 0 && !_in_string(st)
      push!(out, String(take!(buf)))
    else
      print(buf, text[i:prevind(text, j)])
    end
    i = j
  end
  push!(out, String(take!(buf)))
  return out
end

"""
    _py_stmt_targets(text) -> Vector{String}

Every name one statement may bind, without its value (#948): the targets of a plain, chained or
augmented assignment; the names a `from … import` or `import` binds, or `"*"` for a star import; a
`def`/`class` name; a `for` target and a `with`/`except … as` name; and, for a one-line compound
statement (`if DEBUG: X = 1`, `try: from .local import X`) or a `;`-joined line, everything its parts
bind. It answers "could this statement have rebound the name", never "to what", so over-reporting
only costs a resolution, never a wrong value.
"""
function _py_stmt_targets(text::AbstractString)::Vector{String}
  out = String[]
  add!(n) = (n = strip(n); Base.isidentifier(n) && push!(out, String(n)))
  parts = filter(!isempty ∘ strip, _py_split_top(text, ';'))
  if length(parts) > 1
    foreach(p -> append!(out, _py_stmt_targets(p)), parts)
    return out
  end
  t = strip(text)
  isempty(t) && return out
  m = match(_PY_DEF_OR_CLASS_RE, t)
  m === nothing || return push!(out, String(m.captures[1]))
  im = match(_FROM_IMPORT_RE, t)
  if im !== nothing
    rest = strip(String(im.captures[2]), ['(', ')', ' '])
    rest == "*" && return push!(out, "*")
    for item in split(rest, ',')
      isempty(strip(item)) || add!(split(strip(item), r"\s+as\s+")[end])
    end
    return out
  end
  if startswith(t, "import ")
    # `import a.b` binds `a`; `import a.b as c` binds `c`.
    for item in split(t[nextind(t, 6):end], ',')
      ps = split(strip(item), r"\s+as\s+")
      add!(length(ps) > 1 ? ps[end] : split(ps[1], '.')[1])
    end
    return out
  end
  # `(X := 50)` binds X wherever it appears; over-binding only costs a resolution.
  for wm in eachmatch(r"([A-Za-z_]\w*)\s*:=", t)
    add!(wm.captures[1])
  end
  tm = match(r"^type\s+([A-Za-z_]\w*)", t)              # PEP 695 `type X = …`
  tm === nothing || return push!(out, String(tm.captures[1]))
  if occursin(_PY_BLOCK_HEADER_RE, t)
    fm = match(r"^(?:async\s+)?for\s+(.+?)\s+in\b", t)
    fm === nothing || foreach(add!, split(replace(fm.captures[1], r"[()\[\]*]" => ""), ','))
    # `with ctx() as (a, X):` binds every name in the parentheses.
    for am in eachmatch(r"\bas\s+(\([^)]*\)|[A-Za-z_]\w*)", t)
      foreach(add!, split(replace(am.captures[1], r"[()*]" => ""), ','))
    end
    # A `case` pattern binds its capture names; every identifier in it is a safe over-approximation.
    if startswith(t, "case")
      for im in eachmatch(r"[A-Za-z_]\w*", t[nextind(t, 4):something(findlast(':', t), lastindex(t) + 1) - 1])
        add!(im.match)
      end
    end
    # A one-line compound statement carries its body after the header's top-level colon.
    segs = _py_split_top(t, ':')
    length(segs) > 1 && append!(out, _py_stmt_targets(join(segs[2:end], ':')))
    return out
  end
  am = match(_PY_AUGMENTED_RE, t)
  am === nothing || return push!(out, String(am.captures[1]))
  # A plain or CHAINED assignment: `X = Y = 50` binds both.
  rest = t
  while (kv = _split_top_level_assign(rest)) !== nothing
    lhs = kv[1]
    ann = findfirst(':', lhs)
    ann === nothing || (lhs = lhs[firstindex(lhs):prevind(lhs, ann)])
    foreach(add!, split(replace(lhs, r"[()\[\]*]" => ""), ','))
    rest = kv[2]
  end
  return out
end

"""
    _py_const_bindings(stmts, base) -> Dict{String, Vector{Tuple{Int, String}}}

Every binding of a name in one namespace, in source order, as `(lineno, rhs_text)` (#948). `base` is
the namespace's own indent: `0` for a module, `nothing` for a class body, which takes the indent of
its first statement.

**Every** binding is recorded, not only the literal ones, because the reader asks "what does this name
hold at line N", and a later rebinding answers it. `MAX_LEN = 10` followed by
`MAX_LEN = compute()` must not resolve to `10`. Only a plain `NAME = <rhs>` at the namespace's own
level keeps its right-hand side. Every other binding form ([`_py_stmt_targets`](@ref)) is stored with
an EMPTY one, which no reader treats as a literal — and so is any binding inside an
`if`/`try`/`for`/`with` block, which may or may not have run: the realistic case is
`try: from .local_settings import MAX_LEN`, which an earlier literal must not survive. A star import
is recorded under the key `"*"`, since it may rebind any name.

Statements nested under a `def` or `class` header are skipped: they bind names in another namespace.
`_py_classes` already lifts a class's own body out, and that body is read through its own call.
"""
function _py_const_bindings(stmts::Vector{PyStmt}, base::Union{Int, Nothing})
  out = Dict{String, Vector{Tuple{Int, String}}}()
  isempty(stmts) && return out
  base = something(base, minimum(s.indent for s in stmts))
  bind!(name, lineno, rhs) = push!(get!(out, String(name), Tuple{Int, String}[]), (lineno, String(rhs)))
  unknown!(s) = foreach(n -> bind!(n, s.lineno, ""), _py_stmt_targets(s.text))
  nested = :none       # what the most recent `base`-level header opened: :none, :block or :scope
  for s in stmts
    if s.indent > base
      nested === :scope || unknown!(s)
      continue
    end
    s.indent < base && continue
    nested = :none
    if match(_PY_DEF_OR_CLASS_RE, s.text) !== nothing
      unknown!(s)
      nested = :scope
      continue
    end
    if occursin(_PY_BLOCK_HEADER_RE, s.text)
      unknown!(s)
      nested = :block
      continue
    end
    # The one binding whose value is kept: `NAME = rhs` (or `NAME: T = rhs`), not chained, not part of
    # a `;`-joined line.
    kv = count(!isempty ∘ strip, _py_split_top(s.text, ';')) == 1 ?
         _split_top_level_assign(rstrip(s.text, [';', ' '])) : nothing
    if kv !== nothing && _split_top_level_assign(kv[2]) === nothing
      lhs = kv[1]
      ann = findfirst(':', lhs)
      ann === nothing || (lhs = String(strip(lhs[firstindex(lhs):prevind(lhs, ann)])))
      if Base.isidentifier(lhs)
        bind!(lhs, s.lineno, kv[2])
        continue
      end
    end
    unknown!(s)
  end
  return out
end

#═══════════════════════════════════════════════════════════════════════════════
# SECTION: The Django import engine — one or many apps (#346)
#═══════════════════════════════════════════════════════════════════════════════
# A Django project splits its models across apps, and PormG is structurally one models file per
# DATABASE, not per app: `planner.jl` resolves ONE `joinpath(db, settings.model_file)`, and
# `_load_current_models` includes that ONE file into ONE temp module. So every app in a project is
# emitted into a single module — which is also what makes a cross-app `ForeignKey("core.Spectator")`
# resolvable at all, since `_resolve_target_model` is a BINDING lookup in one module and nothing else.
#
# Definition order inside that module is irrelevant: `ForeignKey` stores `.to` as a String and only
# resolves in `set_models`, after the whole module body has run.
#
# Both arities of `import_models_from_django` are this one engine. The single-app method is the
# one-app case, so the target resolution below fixes three spellings that were broken there too:
# `"self"`, `"myapp.Thing"` naming the file's own app, and `settings.AUTH_USER_MODEL`. All three used
# to reach the generated file verbatim and throw at `set_models` — there is no `"self"` handling
# anywhere in `src/`.

"""
    _DjangoApp

One app in an import run: its Django **app label** and the parsed class graph of its `models.py`.

`label === nothing` is the unlabelled single-app import (no `django_prefix`), where PormG derives the
physical table from the logical name and nothing is pinned as `db_table`, except for a
leading-underscore class, whose table is pinned because no model name may start with `_` (#1095).
A label is never `""` —
`_django_app_label` normalizes an empty prefix to `nothing` before it reaches here, and the multi-app
method rejects an empty label outright.
"""
struct _DjangoApp
  label::Union{Nothing, String}
  graph::NamedTuple
end

"""
    _DjangoClass

One imported Python class and the identity the generated file gives it.

- `class` is the Python class name, verbatim — the name Django derives its own table and join columns
  from, so it stays available even when the emitted name diverges from it.
- `name` is what becomes `model.name`: the basis for BOTH the positional slot (`lowercase(name)`) and
  the binding (`uppercasefirst(name)`). Equal to `class` unless a cross-app collision forced an
  app-qualified name or `binding_overrides` renamed it.
- `binding` is the Julia binding, precomputed in pass 1 because a cross-app FK has to be rewritten to
  its target's binding before the target has been rendered.
- `overridden` records that `name` came from `binding_overrides`, which changes one thing: a residual
  collision is an ERROR rather than a silent digit suffix. You asked for that exact name.
"""
mutable struct _DjangoClass
  app_index::Int
  app::Union{Nothing, String}
  class::String
  name::String
  binding::String
  overridden::Bool
  # Whether this class will carry a `db_table`, which decides WHICH string `Model_to_str` dedups its
  # positional name on: `lstrip(lowercase(name), '_')` when a table is pinned, plain `lowercase(name)`
  # when it is not (`src/Models.jl`). The collision passes have to compare on the same relation, so
  # they read this rather than guess — guessing "always stripped" invented an order-dependent rename
  # for a pair that collided on neither relation (#346).
  #
  # Decidable here, and only here: an app label pins unconditionally, and the other sources are
  # `Meta.db_table`, which is readable from the graph at construction, and a leading-underscore class
  # name (`_django_class_pins_own_table`, #1095). It cannot be derived later
  # from `name` alone, because by then a rename may have moved it.
  pins_table::Bool
  # The built model, filled during emission. `nothing` until then. It exists so the ManyToMany
  # join-COLUMN pass can consult BOTH ends of a relation: a column's spelling depends on the
  # target's primary key, and the target is often built after its owner.
  model::Union{Nothing, PormGModel}
end

# How a class is spelled in a report — a `@warn`, an error, or a `# PormG:` marker — and in a
# `Meta`-style reference: `core.Spectator` when the app is known, the bare class name otherwise.
#
# Split out of `_django_ref_label` for #371, because pass 2 reports on classes BEFORE it holds a
# `_DjangoClass`: a duplicate declaration, a proxy and a multi-table-inheritance child are all
# reported above the `index.by_ref` lookup, and those are the reports a reader has least other
# context for — a bare 'Spectator' in a project where two apps declare one traces back to neither.
# The two spellings agree by construction: `_django_ref_label` reads `e.class`, which is the same
# verbatim Python class name pass 2 carries in `class_name`.
_django_class_label(app::Union{Nothing, String}, class_name::AbstractString)::String =
  app === nothing ? String(class_name) : string(app, ".", class_name)

_django_ref_label(e::_DjangoClass)::String = _django_class_label(e.app, e.class)

# Lookup key for an app label. `nothing` (unlabelled single-app import) and a label are one namespace
# — an unlabelled import has exactly one app, so there is nothing to collide with.
_django_app_key(app::Union{Nothing, String})::String = app === nothing ? "" : lowercase(app)

# The string `Model_to_str` will dedup this handle on — EXACTLY, not approximately. Under a pinned
# table it strips leading underscores, otherwise it does not (`src/Models.jl`, `_stripped_name`). The
# importer's collision passes must compare on the same relation in both directions:
#
#   - too FINE (plain `lowercase` everywhere) lets `_Foo`/`Foo` in one labelled app through, and
#     `Model_to_str` then renames one `foo`/`foo2` by declaration order, silently and unmarked;
#   - too COARSE (stripping everywhere) manufactures a conflict for a name that keeps its underscore
#     because nothing pins its table (before #1095, an unlabelled `_Internal` beside `Internal`).
#
# Both directions are order-dependent renames, which is the one property these passes exist to
# remove, so neither approximation is the safe one. `pins_table` is carried on the entry precisely so
# this can be exact.
_django_positional_key(name::AbstractString, pins_table::Bool)::String =
  pins_table ? String(lstrip(lowercase(String(name)), '_')) : lowercase(String(name))
_django_positional_key(e::_DjangoClass)::String = _django_positional_key(e.name, e.pins_table)

"""
    _DjangoClassIndex

Every class the run will emit, resolvable three ways: in emission order (`entries`), by
`(app, class)` for a Django `"app.Class"` reference, and by bare class name for an unqualified one.

`auth_candidates` are the classes that inherit `AbstractUser`; `settings.AUTH_USER_MODEL` resolves to
the single one, or errors naming all of them.
"""
struct _DjangoClassIndex
  entries::Vector{_DjangoClass}
  by_ref::Dict{Tuple{String, String}, _DjangoClass}
  by_class::Dict{String, Vector{_DjangoClass}}
  # A Django PROXY has no table of its own — it reads and writes its concrete parent's. So a
  # `ForeignKey("BaseProxy")` is perfectly expressible: it addresses the parent's table, and Django
  # builds it that way. Proxies are not in `by_ref` (they emit no model), so without this they were
  # reported as "not in the imported app set" — which was simply false, and degraded a relation that
  # did not need to be.
  by_proxy::Dict{Tuple{String, String}, _DjangoClass}
  auth_candidates::Vector{_DjangoClass}
  auth_user::Union{_DjangoClass, Nothing}
  # The `auth_user_model` the caller passed, verbatim, or `nothing`. Separates "you told me, and it
  # lives outside this import" (degrade, like any external target — a stock-Django `"auth.User"`)
  # from "I cannot tell which model it is" (hard error). Kept as the STRING so the degrade marker can
  # name the model the user actually meant instead of the `settings.AUTH_USER_MODEL` alias.
  auth_model_ref::Union{Nothing, String}
  # `# PormG:` lines for renames the USER did not ask for — the digit backstop firing on a residual
  # collision. They belong in the artifact, not only in a console warning, and they have no model
  # declaration of their own to sit above, so they are emitted as standalone comments at the top of
  # the generated module (the #70 convention, same as a skipped proxy).
  rename_notes::Vector{String}
end

"""
    _build_class_index(apps, binding_overrides, auth_user_model) -> _DjangoClassIndex

Pass 1 of the import: decide every class's emitted name and Julia binding **before** the first model
is rendered, because a cross-app `ForeignKey` has to name a binding that may not exist yet.

Collision policy, in order:

1. Start from the Python class name. Two classes that derive the same binding — `core.Spectator` and
   `access.Spectator` — are BOTH re-derived as `<app>_<lowercase class>`, never just the second one.
   Renaming only the loser hides which is which, makes the output depend on the order the apps were
   listed, and — because `set_models` keys a reverse accessor on `lowercase(model.name)` — would give
   one of them the accessor `spectator` and the other `spectator2`. `core_spectator` / `access_spectator` says
   what it is.
2. `binding_overrides` replaces the name outright, for a collision or not ("spell this one
   differently" is a legitimate ask).
3. Anything still colliding — two classes in ONE app differing only in case, an app label that
   reproduces another app's qualified name, or a name that lands on a reserved binding — gets a digit
   suffix on the NAME rather than on the binding alone, so `Model_to_str` re-derives exactly the
   binding recorded here and its own `taken_bindings` dedup (#338) is a no-op backstop.

   This is load-bearing since #1095. Until then the two agreed either way, because pass 2 walked the
   same classes in the same order through the same `_dedupe_taken`, so suffixing only the binding was
   an equivalent mutation. Step 3 now claims in its own order (fewer leading underscores first) and
   skips every class's natural name. Pass 2's declaration-order dedup would pick a different loser,
   so only a rename recorded on the name keeps the two in step.
"""
function _build_class_index(apps::Vector{_DjangoApp},
                            binding_overrides::Dict{String, String},
                            auth_user_model::Union{Nothing, String})::_DjangoClassIndex
  entries = _DjangoClass[]
  for (i, app) in enumerate(apps)
    # Mirrors pass 2's duplicate handling, INCLUDING that the guard runs before the kind test: a
    # `class Foo(QuerySet)` followed by a `class Foo(models.Model)` leaves the model unimported
    # (Python binds the last, `graph.index` keeps the first), and pass 2 is where that is reported.
    seen = Set{String}()
    for cls in app.graph.classes
      cls.name in seen && continue
      push!(seen, cls.name)
      # `_is_emitted` is THE predicate for "this class becomes a `Models.Model(...)`", and pass 2's
      # skip block below is the same test spelled out with its reporting. Pass 1 assigns a binding to
      # exactly this set and pass 2 emits exactly this set, so a cross-app FK can never name a
      # binding the generated file does not define — and pass 2 hard-errors if the two ever disagree.
      _is_emitted(app.graph.info[cls.name]) || continue
      # An app label pins a table for every model it covers; without one the other sources are an
      # explicit `Meta.db_table` and a leading-underscore class name (#1095). `_effective_meta` rather
      # than the raw `info[...].meta` so an inherited `db_table` counts exactly as pass 2 will count it.
      pins_table = app.label !== nothing || haskey(_effective_meta(app.graph, cls), "db_table") ||
                   _django_class_pins_own_table(cls.name)
      push!(entries, _DjangoClass(i, app.label, cls.name, cls.name, "", false, pins_table, nothing))
    end
  end

  by_ref = Dict{Tuple{String, String}, _DjangoClass}()
  by_class = Dict{String, Vector{_DjangoClass}}()
  for e in entries
    key = (_django_app_key(e.app), lowercase(e.class))
    # `seen` above is case-SENSITIVE (it guards against the same name declared twice) while this key
    # is lowercased, because Django's own model lookup is. So `class Spectator` and `class spectator` in
    # one app reach here as two entries competing for one key: the second used to overwrite the
    # first, orphaning a binding that was still computed and emitted, and leaving two models pointing
    # at the one table `<app>_spectator`. Django rejects such a project outright ("Conflicting 'spectator'
    # models in application"), so there is nothing to disambiguate toward and erroring costs nothing
    # real.
    if haskey(by_ref, key)
      prior = by_ref[key]
      throw(InvalidMigrationError(
        "import: '$(_django_ref_label(prior))' and '$(_django_ref_label(e))' differ only in case, " *
        "so both name the model '$(lowercase(e.class))' and both derive the table " *
        "'$(e.app === nothing ? lowercase(e.class) : string(e.app, "_", lowercase(e.class)))'. " *
        "Django refuses this too — rename one of the classes."))
    end
    by_ref[key] = e
    push!(get!(by_class, lowercase(e.class), _DjangoClass[]), e)
  end

  # 1. App-qualify EVERY member of a colliding group.
  #
  # TWO equivalences, not one. The Julia binding is `uppercasefirst(name)` and the POSITIONAL name is
  # the coarser one `set_models` keys a reverse accessor on. So `core.Spectator` and `legacy.SPECTATOR`
  # derive DIFFERENT bindings (`Spectator` / `SPECTATOR`) and pass this step untouched, then collide on the
  # positional name downstream, where `Model_to_str`'s `taken_names` dedup renames one to `spectator2`
  # with no warning and no marker — order-dependent, and exactly the outcome app-qualification exists
  # to prevent. Counting both closes it.
  #
  # The positional equivalence is `_django_positional_key`, NOT a plain `lowercase`. Every entry that
  # reaches the qualification below has a label, hence a pinned table, and under a pinned table
  # `Model_to_str` dedups on `lstrip(lowercase(name), '_')` (`src/Models.jl:1789`). Comparing on
  # `lowercase` alone made `_Foo` and `Foo` in one app look distinct here and identical there, so they
  # slipped past qualification and were renamed `foo`/`foo2` by declaration order — silently, which is
  # the defect this pass exists to remove (#346).
  #
  # The two counts CANNOT share one dictionary. Sharing one, a class whose binding and positional key
  # are the SAME string bumped that single key twice and then read its own contribution back as a
  # 2-way collision — `class _thing` alone in a project app-qualified itself to `Racing__thing` for
  # nothing. Separate tables make an entry structurally unable to collide with itself, whatever the
  # two keys happen to spell.
  binding_counts = Dict{String, Int}()
  name_counts = Dict{String, Int}()
  bump!(d, k) = (d[k] = get(d, k, 0) + 1)
  collides(e) = binding_counts[Models._model_binding_name(e.name)] > 1 ||
                name_counts[_django_positional_key(e)] > 1
  for e in entries
    bump!(binding_counts, Models._model_binding_name(e.name))
    bump!(name_counts, _django_positional_key(e))
  end
  for e in entries
    e.app === nothing && continue     # an unlabelled import has no label to qualify with
    collides(e) || continue
    e.name = string(e.app, "_", lowercase(e.class))
  end

  # 2. Explicit overrides.
  _apply_binding_overrides!(entries, by_ref, by_class, binding_overrides)
  # An override that renames an UNLABELLED class also pins its table: `_django_physical_table` pins
  # Django's table whenever the handle differs from the class, so `Model_to_str` then strips a leading
  # underscore from the new name. `pins_table` has to say so, or the collision key below stays
  # unstripped. `"Foo" => "_Bar"` beside `class Bar` was keyed `_bar` here and loaded as `bar` there,
  # and `Model_to_str` silently renamed `Bar` to `bar2`, with no marker (found with #1095). The
  # comparison is the one `_django_physical_table` makes.
  for e in entries
    e.overridden && (e.pins_table |= lowercase(e.name) != lowercase(e.class))
  end

  rename_notes = String[]

  # 3. Final bindings, with the digit backstop applied to the NAME.
  #
  # OVERRIDES CLAIM FIRST, in a pass of their own. Doing it in one pass made the outcome depend on
  # the order the apps were listed: an override colliding with a class LATER in `entries` won and
  # silently digit-suffixed that class, while the same override against an EARLIER class raised. So
  # `binding_overrides = Dict("imports.Batch" => "Spectator")` on a project that also has `core.Spectator`
  # errored with the apps listed one way and quietly renamed `core.Spectator` to `Spectator2` the other —
  # renaming a model the user never mentioned, which is the order-dependence step 1 exists to avoid.
  # An explicit name is a claim on that name, so it is staked before anything can be derived onto it.
  # `taken` holds BOTH equivalences — the binding and `_django_positional_key` — because
  # `Model_to_str` dedups both and only one of them is the Julia identifier. Keeping them in one set
  # is safe: a binding is `uppercasefirst`, a positional key is lowercase with leading underscores
  # stripped, so the only string that could be mistaken for the other is an
  # all-lowercase-and-also-uppercasefirst name, which does not exist for any non-empty string.
  #
  # The positional half uses the SAME key as step 1 — `_django_positional_key`, per entry, which
  # reads `pins_table` rather than assuming. Assuming "always stripped" was a defect (#346): it made
  # an unlabelled `_Foo` collide with an unlabelled `Foo` on a key `Model_to_str` never compared.
  #
  # Since #1095 that pair DOES collide. An unlabelled `_Internal` pins its table `_internal` and takes
  # the positional name `internal`, the one `Internal` derives. Step 1 skips unlabelled entries, so the
  # pair reaches the digit backstop below, and the backstop renames whichever entry claims SECOND. The
  # claim order is therefore not declaration order: entries with fewer leading underscores claim
  # first, so `_Internal` yields to `Internal` (and `__Internal` to both) whichever was declared
  # first. Two UNLABELLED entries with the same count can only share a positional key if their
  # lowercased class names are equal, and the `by_ref` guard above refuses that. So for an unlabelled
  # import the outcome depends on the class names alone. A labelled name that step 1 qualified can
  # still tie with another app's class of the same count (`p._Q` → `p__q` beside `r._P__q`), and app
  # order decides that contrived case, as it did before #1095.
  #
  # Honest about the rest: with step 1 counting the positional equivalence too, the positional check
  # HERE is unreachable for LABELLED entries. Two labelled names that collide on it are qualified to
  # `<app>_<class>` up there, which makes them distinct across apps; within one app they are refused
  # outright by the `by_ref` guard. It stays because the two checks encode one rule — "these two
  # strings must both stay unique" — and splitting the rule so that step 1 enforces it and step 3
  # assumes it is how the original defect got in: step 3 assumed step 1 had covered a case it never
  # checked.
  taken = Set{String}(GENERATED_MODULE_RESERVED_BINDINGS)
  # Keyed on BOTH equivalences, because `conflicts` tests both. Keyed on the binding alone, every
  # POSITIONAL conflict reported `nothing` for its claimant, and the two consumers below read that as
  # "a reserved binding": the marker and the `@warn` blamed the generated module's own imports for a
  # name a `binding_overrides` entry had taken, and — worse — the hard error guarding an override
  # collision never fired, so the caller got exactly the silent rename of an unmentioned model that
  # `docs/src/import_django.md` promises raises instead.
  claimed_by = Dict{String, _DjangoClass}()
  claim!(e, b) = (push!(taken, b); push!(taken, _django_positional_key(e));
                  claimed_by[b] = e; claimed_by[_django_positional_key(e)] = e; e.binding = b)
  conflicts(nm, pins) = Models._model_binding_name(nm) in taken ||
                        _django_positional_key(nm, pins) in taken
  # Whichever entry holds the key this one collided on — the binding if that is what clashed, else
  # the positional name. `nothing` now genuinely means "reserved by the module", not "keyed wrong".
  claimant(e, b) = get(claimed_by, b, get(claimed_by, _django_positional_key(e), nothing))
  for e in entries
    e.overridden || continue
    b = Models._model_binding_name(e.name)
    if conflicts(e.name, e.pins_table)
      other = claimant(e, b)
      owner = other === nothing ? "a binding the generated module reserves for PormG itself" :
                                  "another binding_overrides entry, for '$(_django_ref_label(other))'"
      throw(InvalidMigrationError(
        "import: binding_overrides asks for the Julia binding '$(b)' for " *
        "'$(_django_ref_label(e))', but it is already taken by $(owner). Two models cannot share " *
        "one binding in the generated module — choose another name."))
    end
    claim!(e, b)
  end
  # `sort` is stable, so equal underscore counts keep declaration order. See the #1095 paragraph above.
  leading_underscores(e) = length(e.class) - length(lstrip(e.class, '_'))
  # A suffix never lands on another class's NATURAL name, claimed yet or not. Searching only against
  # `taken` left the outcome order-dependent: with `Internal`, `_Internal` and a declared `_Internal2`,
  # the renamed `_Internal` took `_Internal2` when it claimed first, and the real `_Internal2` was
  # pushed to `_Internal22`. So one binding addressed a different table depending on declaration
  # order. Reserving every natural name up front sends the rename to `_Internal3` in either order.
  natural = Set{String}()
  for e in entries
    e.overridden && continue
    push!(natural, Models._model_binding_name(e.name)); push!(natural, _django_positional_key(e))
  end
  natural_for(nm, pins) = Models._model_binding_name(nm) in natural ||
                          _django_positional_key(nm, pins) in natural
  for e in sort(entries; by = leading_underscores)
    e.overridden && continue
    b = Models._model_binding_name(e.name)
    if conflicts(e.name, e.pins_table)
      # Colliding with an OVERRIDE is a user error with a user fix, so it is reported rather than
      # absorbed. The digit backstop exists for collisions nobody can avoid — two class names that
      # genuinely derive the same binding — not to quietly rename a model the caller never mentioned
      # because a keyword took its name. Order-independent either way now: overrides claim first, so
      # this fires whichever order the apps were listed in.
      other = claimant(e, b)
      if other !== nothing && other.overridden
        # Name the equivalence that actually clashed. An override can collide two ways and only one
        # of them is a binding: `"Circuit" => "Spectator"` takes the BINDING `Spectator`, while
        # `"Circuit" => "SPECTATOR"` takes the MODEL NAME `spectator` that `SPECTATOR` lowers to. Reporting
        # both as "the Julia binding 'Spectator'" sends the reader looking for a name nobody typed.
        took = b in taken ?
          "the Julia binding '$(b)', which is already the derived binding of" :
          "the model name '$(_django_positional_key(e))' — what '$(other.binding)' lowers to — " *
          "which is already derived by"
        throw(InvalidMigrationError(
          "import: binding_overrides gives '$(_django_ref_label(other))' $(took) " *
          "'$(_django_ref_label(e))'. Honouring it would rename '$(_django_ref_label(e))' to " *
          "something you did not choose — pick another name, or override both."))
      end
      base = e.name
      suffix = 2
      while conflicts(string(base, suffix), e.pins_table) || natural_for(string(base, suffix), e.pins_table)
        suffix += 1
      end
      # A rename nobody asked for is reported (#70): the artifact carries a marker naming the class
      # it collided with, and the console gets a @warn. Before, `class CASCADE` quietly became
      # `CASCADE2` and nothing anywhere said why the binding you expected is not the binding you got.
      other = claimant(e, b)
      # Name the equivalence that clashed, as the override error above does. An unlabelled `_Internal`
      # beside `Internal` (#1095) keeps its binding free and loses only the MODEL NAME `internal`;
      # calling that "the Julia binding '_Internal'" names a binding nobody holds.
      wanted = b in taken ? "the Julia binding '$(b)'" :
                            "the model name '$(_django_positional_key(e))'"
      @warn "import: a binding or model name is already claimed; this model was renamed to keep the generated file loadable" class=_django_ref_label(e) wanted=wanted renamed_to=Models._model_binding_name(string(base, suffix)) taken_by=(other === nothing ? "a reserved binding" : _django_ref_label(other))
      push!(rename_notes, "# PormG: '$(_django_ref_label(e))' would be $(wanted), which is already " *
                          (other === nothing ? "reserved by the generated module's own imports" :
                                               "used by '$(_django_ref_label(other))'") *
                          " — emitted as '$(Models._model_binding_name(string(base, suffix)))' " *
                          "instead. Its db_table below still names the real table. Use " *
                          "binding_overrides to choose a different name.")
      e.name = string(base, suffix)
      b = Models._model_binding_name(e.name)
    end
    claim!(e, b)
  end

  # Proxy → the concrete model whose table it shares. Resolved AFTER `by_ref`/`by_class` are
  # complete, because the parent may live in another app. Iterated to a fixpoint so a proxy of a
  # proxy (legal Django) lands on the concrete model at the bottom rather than on an intermediate
  # that emits nothing either; the loop is bounded by the number of proxies, so a malformed cycle
  # stops instead of spinning.
  #
  # The parent is found through the class `_classify_class!` RESOLVED the base to (`mti_parent_ref`),
  # keyed exactly as `by_ref` is, never by matching the base as written against Django references
  # (#1180). The written token is whatever the models.py spelled: `RacingDriver` after an `import …
  # as`, `racing_models.Driver` or `racing.models.Driver` through a module. None of those is a class
  # name or an `app.Class` pair, so the proxy never resolved and every relation to it degraded with a
  # marker saying the target was not in the import, which was false. Resolving through the pair also
  # removes the guess the old lookup had to make for a bare name two apps declare: the classifier
  # already followed this module's own imports to one of them.
  by_proxy = Dict{Tuple{String, String}, _DjangoClass}()
  # Keyed on `graph.self`, not on the position in `apps`, for the reason the enum copy loop in
  # `_import_django_apps` states: the two agree today and nothing here enforces it.
  scope_app_key = Dict(app.graph.self => _django_app_key(app.label) for app in apps)
  pending = Tuple{Tuple{String, String}, Tuple{String, String}}[]   # (proxy key, parent key)
  for app in apps
    for cls in app.graph.classes
      ci = app.graph.info[cls.name]
      (ci.proxy && ci.mti_parent_ref !== nothing) || continue
      (scope, parent_class) = ci.mti_parent_ref
      haskey(scope_app_key, scope) || continue
      push!(pending, ((_django_app_key(app.label), lowercase(cls.name)),
                      (scope_app_key[scope], lowercase(parent_class))))
    end
  end
  for _ in 1:(length(pending) + 1)
    progressed = false
    for (proxy_key, parent_key) in pending
      haskey(by_proxy, proxy_key) && continue
      # The parent is concrete, or is itself a proxy that has already resolved — a proxy of a proxy,
      # possibly across apps, which is what the outer loop iterates for.
      target = get(by_ref, parent_key, nothing)
      target === nothing && (target = get(by_proxy, parent_key, nothing))
      target === nothing && continue
      by_proxy[proxy_key] = target
      progressed = true
    end
    progressed || break
  end

  # Django's `AbstractUser` columns reach a class through abstract bases too, which is what
  # `_inherits_auth_user` walks. Collected here so `settings.AUTH_USER_MODEL` can resolve, and so the
  # error for an ambiguous project can NAME the candidates rather than just count them.
  auth_candidates = [e for e in entries
                     if _inherits_auth_user(apps[e.app_index].graph,
                                            apps[e.app_index].graph.index[e.class])]
  # An EXPLICIT `auth_user_model` that names nothing in this import is not an error — it is the
  # answer for a stock-Django project (#346). `AUTH_USER_MODEL = "auth.User"` is Django's default,
  # and `django.contrib.auth` is not a models.py anyone hands this importer, so there is no candidate
  # to find and no way to import one. Erroring left such a project — the most common shape there is —
  # with no way in at all: the auth branch threw before the degrade path could run, and the message
  # told the user to pass a keyword that then produced a different error.
  #
  # Saying "the user model is auth.User" is information, not a mistake: the importer now knows the
  # target is deliberately outside the set, so those relations degrade like any other external
  # target, with a marker each. The hard error is reserved for the case where the importer genuinely
  # CANNOT TELL — no keyword and not exactly one `AbstractUser` subclass.
  auth_user = if auth_user_model !== nothing
    found = _lookup_class_ref(auth_user_model, nothing, by_ref, by_class; role = "auth_user_model")
    # Deliberately external (`"auth.User"`) and a typo (`"access.Subscriber"`) are indistinguishable
    # here — both name a model this import does not have. So it is not an error, and it is not
    # silent either: the console says it once, up front, and every relation it governs carries its
    # own `# PormG:` marker naming the model that was not found.
    found === nothing && @warn(
      "import: auth_user_model names no imported model, so every settings.AUTH_USER_MODEL relation " *
      "will be imported as a plain column. Expected for a stock-Django project (auth.User); a typo " *
      "otherwise.",
      auth_user_model = auth_user_model,
      imported = sort([_django_ref_label(e) for e in entries]))
    found
  elseif length(auth_candidates) == 1
    auth_candidates[1]
  else
    nothing            # 0 or >1 — an error only if something actually references AUTH_USER_MODEL
  end

  return _DjangoClassIndex(entries, by_ref, by_class, by_proxy, auth_candidates, auth_user,
                           auth_user_model, rename_notes)
end

# Resolve a `"app.Class"` / bare `"Class"` reference against the index, WITHOUT the `"self"` and
# `AUTH_USER_MODEL` special cases (which need a declaring class and the auth user respectively).
# `current_app` biases a bare name to the app that wrote it, exactly as Django does; `nothing` means
# "no home app", which is the case for `auth_user_model` and for `binding_overrides` keys.
#
# Django's own rule for the two-part form: the app label matches as written and the MODEL name is
# case-insensitive (`apps.get_model` lowercases it), so `"core.Spectator"` and `"core.spectator"` are the
# same reference. Matched case-insensitively on both halves here — app labels are lowercase by
# Django convention, so the extra tolerance can only help.
function _lookup_class_ref(ref::AbstractString, current_app::Union{Nothing, String},
                           by_ref::Dict{Tuple{String, String}, _DjangoClass},
                           by_class::Dict{String, Vector{_DjangoClass}};
                           role::String = "relation target")::Union{_DjangoClass, Nothing}
  text = strip(String(ref))
  isempty(text) && return nothing
  if occursin('.', text)
    parts = split(text, '.')
    length(parts) == 2 || return nothing
    return get(by_ref, (lowercase(strip(parts[1])), lowercase(strip(parts[2]))), nothing)
  end
  # Same app wins, then a globally unique class name.
  if current_app !== nothing
    same = get(by_ref, (_django_app_key(current_app), lowercase(text)), nothing)
    same === nothing || return same
  end
  candidates = get(by_class, lowercase(text), _DjangoClass[])
  length(candidates) == 1 && return candidates[1]
  if length(candidates) > 1
    # `role` because this function also resolves `auth_user_model` and `binding_overrides` keys, and
    # a message calling one of those a "relation target" sends the reader looking at their models
    # instead of at the keyword they typed.
    throw(InvalidMigrationError(
      "import: the $(role) '$(text)' is ambiguous — " *
      join(("'$(_django_ref_label(c))'" for c in candidates), " and ") *
      " both define it. Qualify it the way Django does, as \"<app_label>.$(text)\"."))
  end
  return nothing
end

# Validate and apply `binding_overrides`. Every rejection is a hard error on purpose: an override is
# an explicit instruction, and one that silently does nothing (a typo'd key, a value that cannot be
# the emitted binding) is the failure mode this importer exists to avoid.
function _apply_binding_overrides!(entries::Vector{_DjangoClass},
                                   by_ref::Dict{Tuple{String, String}, _DjangoClass},
                                   by_class::Dict{String, Vector{_DjangoClass}},
                                   binding_overrides::Dict{String, String})
  isempty(binding_overrides) && return nothing
  # Two keys can name ONE class — `"core.Spectator"` and a bare `"Spectator"` — and the second silently
  # won, discarding the first with no diagnostic. That is the exact failure this function's own
  # contract says it exists to prevent.
  claimed = Dict{_DjangoClass, String}()
  for key in sort(collect(keys(binding_overrides)))     # sorted: one bad key reports the same first
    value = binding_overrides[key]
    target = _lookup_class_ref(key, nothing, by_ref, by_class; role = "binding_overrides key")
    if target !== nothing && haskey(claimed, target)
      throw(InvalidMigrationError(
        "import: binding_overrides names '$(_django_ref_label(target))' twice — as \"$(claimed[target])\" " *
        "and as \"$(key)\" — asking for two different bindings for one model. Keep one key."))
    end
    target === nothing || (claimed[target] = key)
    target === nothing && throw(InvalidMigrationError(
      "import: binding_overrides key \"$(key)\" names no imported model. Spell it as Django does — " *
      "\"<app_label>.<ClassName>\", or the bare class name when it is unambiguous. Imported: " *
      "$(join(sort([_django_ref_label(e) for e in entries]), ", "))."))
    Base.isidentifier(value) || throw(InvalidMigrationError(
      "import: binding_overrides asks for '$(value)' as the Julia binding of " *
      "'$(_django_ref_label(target))', which is not a legal Julia identifier — the generated file " *
      "would not parse."))
    isempty(lstrip(value, '_')) && throw(InvalidMigrationError(
      "import: binding_overrides asks for '$(value)' as the Julia binding of " *
      "'$(_django_ref_label(target))'. An all-underscore identifier is write-only in Julia: the " *
      "file would load and the model would be invisible to every binding lookup, with no error."))
    # The binding is `uppercasefirst(model.name)` and the override BECOMES `model.name`, so a
    # value that is not already uppercase-first would be emitted as something else — silently not
    # the name that was asked for.
    uppercasefirst(value) == value || throw(InvalidMigrationError(
      "import: binding_overrides asks for '$(value)' as the Julia binding of " *
      "'$(_django_ref_label(target))', but a model binding is `uppercasefirst(name)` — so that " *
      "would be emitted as '$(uppercasefirst(value))'. Write it capitalized: " *
      "'$(uppercasefirst(value))'."))
    target.name = value
    target.overridden = true
  end
  return nothing
end

"""
    _resolve_relation_targets!(fields_dict, owner, index, strict_relations, markers) -> Nothing

Rewrite every FK/O2O/M2M target in `fields_dict` to the Julia BINDING of the model it names, and
degrade the ones that name nothing in this import.

Runs on the field `Dict` rather than on a built `ModelType` so that degrading a field is a plain
replace-or-`delete!`, and so `model.field_names` is computed once from the final set.

Resolution order is Django's: `"self"` → `settings.AUTH_USER_MODEL` → `"<app>.<Class>"` → a bare
class name, same app first and then a globally unique one.

**Degrade, never drop.** A `ForeignKey("contenttypes.ContentType")` in a project that did not import
`django.contrib` keeps its column as a plain integer and says so in the artifact — the column is
real, only the relation metadata is gone, and PormG's import path is explicitly ETL. Hard-erroring
would make the importer unusable on any project that touches `django.contrib`; `strict_relations =
true` is there for when that is what you want. A ManyToManyField has no column of its own, so an
unresolvable one is dropped rather than degraded.
"""
function _resolve_relation_targets!(fields_dict::Dict{Symbol, Any},
                                    owner::_DjangoClass,
                                    index::_DjangoClassIndex,
                                    strict_relations::Bool,
                                    markers::Vector{String})
  for key in sort(collect(keys(fields_dict)))       # sorted: deterministic markers
    field = fields_dict[key]
    hasproperty(field, :to) || continue
    is_m2m = Models.is_many_to_many_field(field)
    raw = field.to
    raw isa AbstractString || continue              # already a model object; nothing to rewrite

    # `through` is a model reference too, and an unresolvable one is fatal at `set_models`
    # (`Models._declared_target` throws, #1601). Resolve it first so the M2M drops as a unit.
    if is_m2m && field.through isa AbstractString
      through, _ = _resolve_one_target(field.through, owner, index, strict_relations, markers,
                                       String(key), "through model")
      through === nothing && (delete!(fields_dict, key); continue)
      field.through = through.binding
    end

    target, via_proxy = _resolve_one_target(raw, owner, index, strict_relations, markers,
                                            String(key),
                                            is_m2m ? "ManyToManyField target" : "ForeignKey target")
    if target === nothing
      if is_m2m
        delete!(fields_dict, key)
      else
        fields_dict[key] = _degraded_relation_column(field, owner, String(key))
      end
      continue
    end
    field.to = target.binding
    # The join COLUMNS are not decided here: they depend on the TARGET model's primary key, and the
    # target may not be built yet. See `_pin_m2m_join_columns!`, which runs once every model exists.
    #
    # TWO exceptions, settled here because they read the class the field NAMES, and that dies with
    # `ref`. Django names the join columns from `to_model._meta.model_name` and the owner's
    # (`create_many_to_many_intermediary_model`), and a proxy keeps its own `model_name`:
    #
    # - A SELF-relation is decided by those two NAMES, not by the resolved entry: equal names get
    #   `from_<class>_id` / `to_<class>_id`, whatever the app. So a ManyToMany to a proxy of its own
    #   model is NOT one (#1171), and one to a same-named model in another app IS one (#1172).
    #   Neither pin depends on a primary key — Django hardcodes `_id` — so nothing is left for later.
    # - A ManyToManyField pointing at a PROXY. `.to` becomes the concrete parent's binding — that is
    #   the table the relation reads — but the column is `baseproxy_id`, not `base_id`. Deriving it
    #   downstream from `target.class` would emit a column Django never created, and quietly: before
    #   proxies resolved at all this M2M was DROPPED with a marker, so getting it wrong here trades a
    #   loud failure for a silent one.
    if is_m2m && field.through === nothing
      named = via_proxy === nothing ? target.class : String(via_proxy)
      if lowercase(named) == lowercase(owner.class)
        field.source_field = string("from_", lowercase(owner.class), "_id")
        field.target_field = string("to_", lowercase(owner.class), "_id")
      elseif via_proxy !== nothing && field.target_field === nothing
        field.target_field = string(lowercase(named), "_id")
      end
    end
  end
  return nothing
end

"""
    _pin_m2m_join_columns!(index) -> IdDict{Any, Vector{String}}

Pin `source_field` / `target_field` on every auto-derived `ManyToManyField` whose columns PormG would
otherwise spell differently from Django.

Django's join-table columns are **always** `<lowercased class name>_id` — the primary key's own name
never enters it. PormG's `_many_to_many_column_name` derives `<lowercased model.name>_<pk field>`, so
the two agree only while BOTH of these hold:

- the emitted `model.name` is still the class name — a cross-app collision rename or a
  `binding_overrides` entry breaks it, and so does a leading-underscore class with a pinned table,
  whose positional name `Model_to_str` strips (`_Foo` loads as `foo`, so PormG derives `foo_id` where
  Django created `_foo_id`). Compared on `_django_positional_key`, the name the model loads under;
  comparing `model.name` missed the stripped case (#1095);
- the model's primary key is called `id` — a legacy schema with `ref_code = CharField(primary_key=True)`
  breaks it, and then PormG addresses `driver_ref_code` where Django created `driver_id`.

Pinned exactly when one of those fails, never speculatively, so the common case stays clean. This
runs as a separate pass because the target's primary key is only knowable once the target model is
built, and models are built in app order.

A self-referential M2M is the one case where Django does not use `<class>_id` at all: one table
cannot carry the same column twice, so it names the ends `from_<class>_id` / `to_<class>_id`. That
case was unreachable before #346 — `ManyToManyField("self")` died at `set_models` — so resolving
`"self"` without this would have traded a loud failure for a join table with one column doing two
jobs. Django decides it by NAME — the class the field names against the owner's, app label ignored —
so it is pinned in `_resolve_relation_targets!`, the last place that still knows the named class
(#1171, #1172). Deciding it here, by `target === owner`, gave a ManyToMany to a proxy of its own
model the `from_` / `to_` pair, and one to a same-named model in another app two `driver_id`s.

The same defect for hand-written models was #364, now fixed in `_relation_from_many_to_many`, which
derives `from_<model>_<pk>` / `to_<model>_<pk>` for a self-relation. This pin is therefore no longer
load-bearing for an `id`-keyed model — the two derivations agree byte for byte — but it is still
required for any other primary key, because Django hardcodes `_id` where PormG carries the pk field
name. Pinning both ends also routes the field down the explicit branch, which is what keeps the
importer's output independent of PormG's own derivation — and PormG's keys on the model, where
Django's keys on the name.

A field whose Django column cannot be a PormG field name is **dropped**, and the returned
`# PormG:` markers (keyed by the owning model) say so (#1140). On the auto path a join column is a
field of the synthesized through model, and `__` is the lookup separator, so `ManyToManyField`
refuses it at load. Emitting it aborted the whole generated module. Every class name that produces
one is a name Django refuses too (`models.E023`: a leading or trailing `_`; `models.E024`: `__`):
`_Driver`'s self-relation gives `from__driver_id`, and `Driver_` gives `driver__id`. A hand-written
`through` model can still reach that table: its foreign keys carry the column as `db_column`.
"""
function _pin_m2m_join_columns!(index::_DjangoClassIndex)
  by_binding = Dict{String, _DjangoClass}()
  for e in index.entries
    e.model === nothing || (by_binding[e.binding] = e)
  end
  # `get_model_pk_field` THROWS when a model carries more than one primary key, and a model still
  # can: a class that declares `primary_key=True` on two fields outright builds without complaint —
  # nothing counts primary keys at declaration — so the throw stays reachable from any models.py.
  # `set_models` raises it only for a model that OWNS a ManyToManyField (relation wiring reads the
  # key); otherwise the model registers cleanly and throws at the first read. (The commonest source
  # used to be an `AbstractUser` subclass with a key of its own, which this importer handed a second,
  # injected `id`; that is fixed at the root in `_import_django_apps` — #369.)
  # Calling it eagerly for every entry turned the throw into a raw `ModelDefinitionError` that
  # aborted the WHOLE import — no file, no marker, every other model lost — for a project that has
  # no ManyToManyField anywhere, on both arities. So it is called lazily, only for models that
  # actually own an auto-derived M2M, and a throw skips the pin rather than the import: the field
  # keeps PormG's own derivation, exactly as before this pass existed. The two-primary-key model is
  # broken either way; that is not this pass's to fix or to escalate.
  dropped = Tuple{_DjangoClass, String, Vector{String}}[]
  pk_cache = Dict{_DjangoClass, Union{Nothing, String}}()
  function pk_name(e)
    get!(pk_cache, e) do
      try
        s = Models.get_model_pk_field(e.model)
        s === nothing ? nothing : String(s)
      catch err
        err isa PormGError || rethrow()
        @warn "import: cannot read the primary key, so ManyToMany join columns are left derived" class=_django_ref_label(e) exception=err
        nothing
      end
    end
  end
  for owner in index.entries
    owner.model === nothing && continue
    for (field_name, field) in owner.model.fields
      Models.is_many_to_many_field(field) || continue
      field.through === nothing || continue
      target = field.to isa AbstractString ? get(by_binding, field.to, nothing) : nothing
      (target === nothing || target.model === nothing) && continue
      owner_pk = pk_name(owner)
      target_pk = pk_name(target)
      # An unreadable primary key means "do not know", not "not `id`" — pinning on a guess would
      # write a column name into the artifact with nothing behind it.
      # A Django self-relation arrives with both ends pinned (`_resolve_relation_targets!`), so
      # `target === owner` here is the owner's table reached through a proxy of it: two plain
      # columns in Django, the target's already pinned to the proxy. PormG would derive this
      # `source_field` the same; it is pinned so the line states both of Django's columns.
      if field.source_field === nothing && owner_pk !== nothing &&
         (_django_positional_key(owner) != lowercase(owner.class) || owner_pk != "id" || target === owner)
        field.source_field = string(lowercase(owner.class), "_id")
      end
      if field.target_field === nothing && target_pk !== nothing &&
         (_django_positional_key(target) != lowercase(target.class) || target_pk != "id")
        field.target_field = string(lowercase(target.class), "_id")
      end
      # #1140: each end's Django column — the pin when one is set, `<class>_id` otherwise, which is
      # also what PormG derives whenever no pin was needed. On the auto path that string is a FIELD
      # name of the synthesized through model, so it must pass the same rule as any field name.
      bad = filter(!_loadable_m2m_column, [something(field.source_field, string(lowercase(owner.class), "_id")),
                                           something(field.target_field, string(lowercase(target.class), "_id"))])
      isempty(bad) || push!(dropped, (owner, field_name, bad))
    end
  end
  # Removed after the walk, never while iterating `fields`.
  out = IdDict{Any, Vector{String}}()
  for (owner, field_name, bad) in dropped
    # The join table leaves with the field, and nothing else in the artifact records it, so the
    # marker carries it: a through model declared without it would address a table Django never
    # created. Unpinned only when the import pinned no table for the owner, which means no app label
    # was known to spell Django's.
    join_table = owner.model.fields[field_name].db_table
    delete!(owner.model.fields, field_name)
    label = _django_ref_label(owner)
    cols = join(("'$(c)'" for c in bad), " and ")
    which = length(bad) == 1 ? "its join column $(cols) contains" : "its join columns $(cols) contain"
    table = join_table === nothing ? "the join table Django created" : "'$(join_table)'"
    @warn "import: a ManyToManyField whose join column contains __ cannot be declared; dropped" class=label field=field_name columns=bad
    push!(get!(out, owner.model, String[]),
          "# PormG: '$(label).$(field_name)' is not imported — $(which) '__', " *
          "PormG's lookup separator (Django refuses the class name it comes from too: models.E023/E024). " *
          "Declare a through model on $(table) with one foreign key per end, each naming its column in " *
          "db_column, and pin source_field / target_field to those keys.")
  end
  return out
end

"""
    _pin_through_join_keys!(index) -> IdDict{Any, Vector{String}}

Pin `source_field` / `target_field` on a `through=` ManyToManyField whose end PormG cannot name
(#1198). Return one `# PormG:` marker per field dropped, keyed by the owning model.

`set_models` names an unpinned end from its model's name, `<model>_<pk>`, before it reads the
through model (`Models._relation_from_many_to_many`). For a class Django refuses (`Driver_`,
models.E023; `Pit__stop`, models.E024) that name is `driver__id`, which carries PormG's lookup
separator, so `set_models` raised and the whole generated module failed to load. A pin skips the
derivation, and it is what Django does: the end is the through model's key to that model, named by
`through_fields` or, failing that, the single key to it.

For each ManyToMany whose through model is in the import:

- an end pinned by `through_fields` (`parse_field_args`) must name a foreign key on the through
  model that points at that end; otherwise `set_models` refuses it (Django's `fields.E338` /
  `E339`), so the field is dropped with a marker;
- when every unpinned end's derived name loads, nothing is pinned, so the common case is
  byte-identical;
- when one cannot load, every unpinned end is pinned to the through model's single key to it, so the
  file states both of Django's keys; an end with none or several makes the field unloadable, and it
  is dropped with a marker naming `through_fields` as the fix.

Runs after every model exists, like `_pin_m2m_join_columns!`, and before
`_pin_unloadable_reverse_accessors!`, which must not count a field this pass drops.
"""
function _pin_through_join_keys!(index::_DjangoClassIndex)
  by_binding = Dict{String, _DjangoClass}()
  for e in index.entries
    e.model === nothing || (by_binding[e.binding] = e)
  end
  # The same lazy read `_pin_m2m_join_columns!` makes: a two-primary-key model throws, and that must
  # skip the question rather than the import.
  pk_cache = Dict{_DjangoClass, Union{Nothing, String}}()
  pk_name(e) = get!(pk_cache, e) do
    try
      s = Models.get_model_pk_field(e.model)
      s === nothing ? nothing : String(s)
    catch err
      err isa PormGError || rethrow()
      nothing
    end
  end
  # Asked, not restated: the name `set_models` would derive for an unpinned end, and whether it loads.
  function derived_loads(e)
    pk = pk_name(e)
    pk === nothing && return true          # unknown — leave the end as it was
    try
      Models._many_to_many_column_name(e.model, pk)
      return true
    catch err
      err isa ModelDefinitionError || rethrow()
      return false
    end
  end
  points_at(f, e) = f isa Models.sRelationalColumn &&
                    (f.to isa AbstractString ? f.to == e.binding : f.to === e.model)
  dropped = Tuple{_DjangoClass, String, String}[]
  for owner in index.entries
    owner.model === nothing && continue
    for (field_name, field) in owner.model.fields
      Models.is_many_to_many_field(field) || continue
      field.through isa AbstractString || continue
      through = get(by_binding, field.through, nothing)
      target = field.to isa AbstractString ? get(by_binding, field.to, nothing) : nothing
      (through === nothing || target === nothing) && continue
      ends = ((:source_field, owner, field.source_field), (:target_field, target, field.target_field))
      why = nothing
      for (_, e, given) in ends
        given === nothing && continue
        points_at(get(through.model.fields, given, nothing), e) && continue
        why = "through_fields names '$(chopsuffix(given, "_id"))' for the '$(e.class)' end, but " *
              "'$(through.class)' has no foreign key of that name to '$(e.class)'"
        break
      end
      # Pinned only when an unpinned end cannot be derived, and then both ends, as Django states them:
      # the explicit branch is taken whole, so the file does not depend on PormG's inference.
      broken = [e for (_, e, given) in ends if given === nothing && !derived_loads(e)]
      if why === nothing && !isempty(broken)
        pins = Pair{Symbol, String}[]
        for (slot, e, given) in ends
          given === nothing || continue
          keys_to = sort!([String(k) for (k, f) in through.model.fields if points_at(f, e)])
          if length(keys_to) == 1
            push!(pins, slot => keys_to[1])
            continue
          end
          c = first(broken).class
          check = occursin("__", c) ? " (Django refuses the class name too: models.E024)" :
                  (startswith(c, "_") || endswith(c, "_")) ? " (Django refuses the class name too: models.E023)" : ""
          why = "PormG names its join key from the class name '$(c)', which it cannot load$(check), " *
                "and '$(through.class)' has $(length(keys_to)) foreign keys to '$(e.class)' to pin " *
                "instead. Name the two keys with through_fields=(…) in models.py"
          break
        end
        why === nothing && foreach(p -> setfield!(field, p.first, p.second), pins)
      end
      why === nothing || push!(dropped, (owner, String(field_name), why))
    end
  end
  out = IdDict{Any, Vector{String}}()
  for (owner, field_name, why) in dropped           # removed after the walk, never while iterating
    delete!(owner.model.fields, field_name)
    label = _django_ref_label(owner)
    @warn "import: a through ManyToManyField whose ends cannot be pinned; dropped" class=label field=field_name
    push!(get!(out, owner.model, String[]),
          "# PormG: '$(label).$(field_name)' is not imported — $(why).")
  end
  return out
end

# The rule `ManyToManyField` applies to `source_field` / `target_field` at load, asked rather than
# restated, so the importer cannot emit a pin that the generated file then refuses.
function _loadable_m2m_column(name::String)::Bool
  try
    Models.format_fild_name(name)
    return true
  catch e
    e isa ModelDefinitionError || rethrow()
    return false
  end
end

"""
    _unconstrain_keys_into_unmanaged!(index) -> IdDict{Any, Vector{String}}

Give every managed model's foreign key into an UNMANAGED model `db_constraint = false` (#741), and
return one `# PormG:` marker per key changed, keyed by the owning model.

Django lets a managed model hold an ordinary, constrained `ForeignKey` into a `managed = False` one —
the common way to point at a legacy table or a view. PormG does not: an unmanaged model's table is
never migrated and may be a view, which a foreign key cannot reference, so `set_models` and
`makemigrations` both refuse the constrained key. Imported as written, such a project would produce a
models file that fails to load. The column, its index and every query across the key are unchanged;
only the database constraint is not declared, and the marker and a `@warn` say so.

Runs after every model exists, like `_pin_m2m_join_columns!`, because a key's target may be built
after its owner. A key from an unmanaged model is left alone: its table is never migrated.
"""
function _unconstrain_keys_into_unmanaged!(index::_DjangoClassIndex)
  out = IdDict{Any, Vector{String}}()
  by_binding = Dict{String, _DjangoClass}()
  for e in index.entries
    e.model === nothing || (by_binding[e.binding] = e)
  end
  for owner in index.entries
    owner.model === nothing && continue
    Models.model_is_managed(owner.model) || continue
    for (field_name, field) in owner.model.fields
      field isa Models.sRelationalColumn || continue
      field.db_constraint || continue
      target = field.to isa AbstractString ? get(by_binding, field.to, nothing) :
               field.to isa PormGModel ? findfirst(e -> e.model === field.to, by_binding) : nothing
      target isa AbstractString && (target = by_binding[target])
      (target === nothing || target.model === nothing || Models.model_is_managed(target.model)) && continue
      # What the field constructor does for `db_constraint = false`: such a key always carries an index.
      field.db_constraint = false
      field.db_index = true
      owner_label, target_label = _django_ref_label(owner), _django_ref_label(target)
      @warn "import: a key into an unmanaged model is imported without its database constraint" class=owner_label field=field_name target=target_label
      push!(get!(out, owner.model, String[]),
            "# PormG: '$(owner_label).$(field_name)' points at the unmanaged '$(target_label)', so it is " *
            "imported with db_constraint = false — PormG does not migrate that table, which may be a view.")
    end
  end
  return out
end

"""
    _pin_unloadable_reverse_accessors!(index, settings) -> IdDict{Any, Vector{String}}

Give a `related_name` to every foreign key, one-to-one or `through=` ManyToMany whose DERIVED reverse
accessor `set_models` would refuse (#1174, #1198), and return one `# PormG:` marker per relation
changed, keyed by the owning model.

With no `related_name`, the accessor is the owner's lowercased model name, or `<model>_<field>` in a
group of relations to one target (`Models._derived_reverse_accessor`). A class Django itself refuses
(`Driver_`, models.E023; `Pit__stop`, models.E024) gives a name that ends with `_` or contains `__`,
which can never be a lookup-path segment. `set_models` raises on it, and that aborted the whole
generated module for the sake of one relation's reverse name. Only that name cannot be carried over —
Django's own (`driver_`, `driver__set`) has the same fault — so the column and the forward relation
are kept and the name is invented: the derived one with `__` runs collapsed and trailing `_`
stripped (`driver`, `pit_stop`, `driver_home_id`), plus a digit when the target already holds it
through one of its fields or another relation's accessor.

Runs after every model exists, like `_pin_m2m_join_columns!`: a target's other accessors come from
models that may be built after it, and a ManyToMany that pass dropped no longer counts. The accessor
is computed with `set_models`' own helpers and `settings`, the configuration the file is loaded with,
so the derivation is asked rather than restated.
"""
function _pin_unloadable_reverse_accessors!(index::_DjangoClassIndex, settings::PormGSettings)
  out = IdDict{Any, Vector{String}}()
  by_binding = Dict{String, _DjangoClass}()
  for e in index.entries
    e.model === nothing || (by_binding[e.binding] = e)
  end
  # Every relation into each target, with the accessor `set_models` will register for it, counted
  # per (owner, target) as `Models._collect_relation_targets` counts: keys and many-to-many together.
  incoming = IdDict{_DjangoClass, Vector{Tuple{_DjangoClass, String, Any, String}}}()
  prefix = Models._django_app_label(settings)
  for owner in index.entries
    owner.model === nothing && continue
    # The name the model LOADS with, not the one it was built with: `Model_to_str` writes the
    # positional key, which drops leading `_` when the table is pinned (`_Driver` loads as `driver`,
    # #1095). Then `Models.get_model_name`'s own step, the `<prefix>_` strip, on that string.
    # Deriving from `owner.model` gave `_driver`, a name that never registers, so a pin could take
    # the `driver` that `_Driver` really holds, and a loadable `__Driver` looked unloadable.
    loaded = _django_positional_key(owner)
    model_name = Symbol(prefix === nothing ? loaded : lowercase(replace(loaded, "$(prefix)_" => "")))
    relations = Tuple{String, Any, _DjangoClass}[]
    for (field_name, field) in owner.model.fields
      (field isa Models.sRelationalColumn || Models.is_many_to_many_field(field)) || continue
      target = field.to isa AbstractString ? get(by_binding, field.to, nothing) : nothing
      (target === nothing || target.model === nothing) && continue
      push!(relations, (String(field_name), field, target))
    end
    for (field_name, field, target) in relations
      n = count(r -> r[3] === target, relations)
      accessor = field.related_name === nothing ?
        Models._derived_reverse_accessor(model_name, field_name, n) : String(field.related_name)
      push!(get!(incoming, target, Tuple{_DjangoClass, String, Any, String}[]),
            (owner, field_name, field, accessor))
    end
  end
  for target in index.entries
    rels = get(incoming, target, nothing)
    rels === nothing && continue
    # Keys and a `through=` ManyToMany alike (#1198). An AUTO ManyToMany on such a class is gone by
    # now (#1140), and a through one is loadable once `_pin_through_join_keys!` pinned its ends.
    unloadable = [r for r in rels if r[3].related_name === nothing && Models._illegal_accessor_name(r[4])]
    isempty(unloadable) && continue
    # One namespace on the target: its fields and every accessor that will register cleanly.
    taken = Set{String}(String(k) for k in keys(target.model.fields))
    for r in rels
      Models._illegal_accessor_name(r[4]) || push!(taken, r[4])
    end
    for (owner, field_name, field, accessor) in unloadable
      stem = rstrip(replace(accessor, r"_{2,}" => "_"), '_')
      isempty(stem) && (stem = "related")
      name, k = String(stem), 2
      while name in taken
        name = string(stem, k)
        k += 1
      end
      push!(taken, name)
      field.related_name = name
      owner_label, target_label = _django_ref_label(owner), _django_ref_label(target)
      fault = occursin("__", accessor) ? "contains '__'" : "ends with '_'"
      check = occursin("__", owner.class) ? " (Django refuses the class name too: models.E024)" :
              (startswith(owner.class, "_") || endswith(owner.class, "_")) ?
                " (Django refuses the class name too: models.E023)" : ""
      @warn "import: a derived reverse accessor cannot be a lookup segment; related_name pinned" class=owner_label field=field_name target=target_label related_name=name
      push!(get!(out, owner.model, String[]),
            "# PormG: '$(owner_label).$(field_name)' is imported with related_name=\"$(name)\" — the " *
            "reverse accessor PormG derives for it on '$(target_label)', '$(accessor)', $(fault), so " *
            "it can never be a lookup-path segment$(check). Django's own reverse name has the same " *
            "fault; '$(name)' is the one to use from '$(target_label)'.")
    end
  end
  return out
end

# One target reference → its class entry, or `nothing` after reporting the degrade.
function _resolve_one_target(raw::AbstractString, owner::_DjangoClass, index::_DjangoClassIndex,
                             strict_relations::Bool, markers::Vector{String},
                             field_key::String, role::String)
  # `parse_field_args` strips the quotes off a plain `"core.Spectator"`, but a value that reached here
  # through another path may still carry them.
  ref = strip(_strip_py_quotes(strip(String(raw))))

  # Django's own literal for a self-referential relation. Matched exactly, as Django does
  # (`RECURSIVE_RELATIONSHIP_CONSTANT`), so a class actually named `Self` is not shadowed.
  ref == "self" && return (owner, nothing)

  if ref == "settings.AUTH_USER_MODEL" || ref == "AUTH_USER_MODEL"
    index.auth_user === nothing && index.auth_model_ref === nothing && throw(InvalidMigrationError(
      "import: field '$(field_key)' on '$(_django_ref_label(owner))' points at " *
      "settings.AUTH_USER_MODEL, but this import cannot tell which model that is — " *
      (isempty(index.auth_candidates) ?
        "no imported class inherits AbstractUser" :
        "$(length(index.auth_candidates)) do: " *
        join(("'$(_django_ref_label(c))'" for c in index.auth_candidates), ", ")) *
      ". Pass auth_user_model = \"<app_label>.<ClassName>\" — including for a stock-Django project " *
      "that never subclassed AbstractUser, where it is auth_user_model = \"auth.User\" and those " *
      "relations then degrade to plain columns like any other target outside the import. This is a " *
      "hard error on purpose: one omitted keyword would otherwise quietly turn every user relation " *
      "in the project into a plain integer column."))
    # Told, and the answer is a model outside the import (`"auth.User"`): fall through to the
    # ordinary degrade path so the column survives and the artifact says the relation did not.
    index.auth_user === nothing || return (index.auth_user, nothing)
    ref = String(index.auth_model_ref)
  end

  resolved = _lookup_class_ref(ref, owner.app, index.by_ref, index.by_class)
  resolved === nothing || return (resolved, nothing)

  # A PROXY names a real, imported table — its concrete parent's. Django's own FK to a proxy
  # addresses that table, so this is a resolution, not a degrade. The PROXY'S OWN name is handed
  # back too: a ManyToManyField's join column is named from the model referenced, so a relation
  # written against `BaseProxy` gets `baseproxy_id` even though the table is the parent's.
  if !isempty(index.by_proxy)
    key = occursin('.', ref) ?
      (let parts = split(ref, '.'); length(parts) == 2 ?
         (lowercase(strip(parts[1])), lowercase(strip(parts[2]))) : ("\0", "\0") end) :
      (_django_app_key(owner.app), lowercase(ref))
    viaproxy = get(index.by_proxy, key, nothing)
    viaproxy === nothing || return (viaproxy, last(split(ref, '.')))
  end

  message = "field '$(field_key)' on '$(_django_ref_label(owner))' — $(role) '$(ref)' is not in " *
            "the imported app set"
  # A single-app import with NO app label cannot match an app-qualified reference at all — it does
  # not know its own label, so `"racing.Circuit"` looks exactly as foreign as `"auth.Permission"`,
  # even when `Circuit` is right there in the file. That is a one-keyword fix and the marker has to
  # say which keyword, or the reader is left staring at a class the file clearly defines.
  hint = (owner.app === nothing && occursin('.', ref)) ?
    " This connection sets no Django app label, so the importer cannot tell whether " *
    "'$(first(split(ref, '.')))' is this file's own app — pass django_prefix = " *
    "\"$(first(split(ref, '.')))\" if it is." : ""
  strict_relations && throw(InvalidMigrationError(
    "import: $(message), and strict_relations = true.$(hint) Import the app that defines it " *
    "alongside this one, or set strict_relations = false to import the column without its relation."))
  @warn "import: relation target is not in the imported app set; the relation is lost" field=field_key class=_django_ref_label(owner) target=ref role=role
  push!(markers, "# PormG: $(message); " *
                 (role == "ManyToManyField target" || role == "through model" ?
                   "the relation is DROPPED — a ManyToManyField has no column of its own." :
                   "imported as a plain column, the relation is lost.") * hint)
  return (nothing, nothing)
end

# An FK/O2O whose target this import cannot name, reduced to the column Django actually created.
# `BigIntegerField` because Django's default primary key has been `BigAutoField` since 3.2, and a
# too-wide integer column reads the same values a narrower one would.
#
# Every column-shaping option is carried over, not just `null`/`blank`. `unique` is the one that
# actually bites: a `OneToOneField` IS a unique column, so dropping the flag would emit a plain
# nullable bigint where the database has a UNIQUE constraint — and the next `makemigrations` would
# propose DROPPING it. `db_index` is the same story one severity down.
function _degraded_relation_column(field, owner::_DjangoClass, field_key::String)
  # A relation that is also the PRIMARY KEY has nowhere to degrade to: `BigIntegerField` cannot be
  # one (it hardcodes `primary_key = false`), and the implicit `id` was already decided in
  # `_import_django_apps` before this pass runs, so none is synthesized to replace it — this field
  # still counted as the key when that ran. Degrading would emit a model with NO primary key — which
  # breaks `save()`, every ManyToManyField touching it, and the migration planner, none of them where
  # a reader would look. Erroring is the honest outcome even under `strict_relations = false`.
  if field.primary_key
    throw(InvalidMigrationError(
      "import: field '$(field_key)' on '$(_django_ref_label(owner))' is BOTH a relation to a model " *
      "outside this import AND the model's primary key (Django's shared-primary-key pattern). It " *
      "cannot be degraded to a plain column: the column type PormG would fall back to cannot be a " *
      "primary key, so the model would come out with none at all. Import the app that defines the " *
      "target alongside this one, or declare the column by hand."))
  end
  kwargs = Dict{Symbol, Any}(:null => field.null, :blank => field.blank,
                             :unique => field.unique, :db_index => field.db_index,
                             :editable => field.editable)
  field.db_column === nothing || (kwargs[:db_column] = field.db_column)
  field.verbose_name === nothing || (kwargs[:verbose_name] = field.verbose_name)
  field.default === nothing || (kwargs[:default] = field.default)
  return Models.BigIntegerField(; kwargs...)
end

# The physical table for one imported class, by Django's rules. The ONE place that composes an app
# label with a class name (#346) — `Model_to_str` used to do it too, from `settings.django_prefix`,
# and the importer had to mirror its precedence to pin M2M join tables correctly.
#
# `Meta.db_table` is ABSOLUTE in Django and overrides the app label. Without a label the app is
# unknown, so usually nothing is pinned and PormG's own derivation stands. That is the status quo for
# an unprefixed single-app import, with the two exceptions below.
#
# That status quo holds only while the handle still IS the class name. `Model_to_str` renders the
# positional slot as `lowercase(model.name)`, and `model.name` is `entry.name` — which pass 1 rewrites
# for a `binding_overrides` entry or for the digit backstop. Once it differs from the class, the
# derivation reproduces the RENAME rather than Django's table: `class Circuit` overridden to `Raceway`
# emitted `Models.Model("raceway")` and silently moved the model to a table Django never created, and
# `class CASCADE` emitted `Models.Model("cascade2")` where the pre-#346 importer correctly emitted
# `Models.Model("cascade")`.
#
# `Model_to_str` has defended against exactly this since #338 — "when dedup actually changes the
# string AND nothing already pinned the table, pin the PRE-dedup name explicitly"
# (`src/Models.jl:1818-1821`), because a rename with nothing pinned leaves the model loading cleanly
# while querying a table that does not exist. Moving the dedup into pass 1 bypassed that guard: the
# name `Model_to_str` now receives is already unique, so its own dedup never fires. Same rule, applied
# where the rename now happens.
#
# A leading-underscore class is the other exception (#1095). Its derived table `_pit_window` cannot be
# the positional name, because the #306 gate refuses a model name starting with `_` at `include` time
# and the whole generated module fails to load. So the table is pinned here, and `Model_to_str` then
# strips the positional slot to `pit_window`, as it does for a labelled `_Internal` (#345) and for
# `inspectdb`'s `name_is_physical_table`.
function _django_physical_table(model, app_label::Union{Nothing, String},
                                class_name::AbstractString,
                                handle::AbstractString)::Union{Nothing, String}
  Models.model_has_db_table(model) && return Models.model_table_name(model)
  app_label !== nothing && return string(app_label, "_", lowercase(class_name))
  _django_class_pins_own_table(class_name) && return lowercase(class_name)
  return lowercase(handle) == lowercase(class_name) ? nothing : lowercase(class_name)
end

# Whether an UNLABELLED class with no `Meta.db_table` still has its table pinned (#1095). Pass 1
# (`pins_table`, which picks the collision key) and pass 2 (`_django_physical_table`, which applies
# the pin) both read this one predicate. If they disagreed, pass 1 would dedup on a key that
# `Model_to_str` never compares, which is the #346 defect.
_django_class_pins_own_table(class_name::AbstractString)::Bool = Base.startswith(class_name, "_")

"""
    _import_django_apps(apps, render_settings; kwargs...) -> Nothing

The shared body of both `import_models_from_django` methods: index every class, render every model
into one module, write the file.
"""
function _import_django_apps(apps::Vector{_DjangoApp}, render_settings::PormGSettings;
                             file::String,
                             model_path::String,
                             auth_user_model::Union{Nothing, String},
                             strict_relations::Bool,
                             strict_fields::Bool,
                             binding_overrides::Dict{String, String},
                             autofields_ignore::Vector{String},
                             parameters_ignore::Vector{String})

  index = _build_class_index(apps, binding_overrides, auth_user_model)

  Instructions = Vector{Any}()
  # #338: two DIFFERENT class names can still sanitize/uppercasefirst to the same Julia binding. One
  # registry per generated file, shared across every class of every app rendered into it. Pass 1
  # already resolved every collision by adjusting `model.name`, so these are no-op backstops now —
  # kept because `Model_to_str` is also reached from `inspectdb`, where nothing pre-resolves.
  taken_bindings = Set{String}(GENERATED_MODULE_RESERVED_BINDINGS)
  taken_names = Set{String}()
  # #347: explicit UniqueConstraint / Index names claimed so far. An index name is unique per
  # database, and `CREATE … IF NOT EXISTS` turns a reused one into a SILENT no-op rather than an
  # error — see `_claim_index_name!`, which owns the rule and the reporting. One registry per
  # generated file, exactly like `taken_bindings` above.
  taken_index_names = Set{String}()
  pending_renders = Tuple{Int, PormGModel, Vector{String}, Dict{String, String}}[]

  # Renames nobody asked for, at the top of the file: they have no declaration of their own to sit
  # above, and a reader who typed `M.Cascade` and got `Cascade2` needs to find out here rather than
  # by grepping the module.
  append!(Instructions, index.rename_notes)

  # #402: give every graph the IMPORT-GATED module scope of every OTHER app.
  #
  # `_django_graph_from_scopes` builds one graph per app and rewrites only `(self, "")` into the
  # gated `mod_scope` — own declarations plus whatever that models.py actually imports, aliases,
  # star-imports and re-export façades included (#370). Every other `(i, "")` it holds is the RAW
  # per-file collection: classes literally declared in that file, and nothing it imported.
  #
  # That distinction was cosmetic while a merged statement resolved under the CHILD's scopes. Now
  # that it resolves under its OWNER's, `(origin, "")` is the only module scope it sees — so leaving
  # it raw makes an ancestor that IMPORTS the enum it uses report "not defined in this file" about a
  # name that is plainly defined and imported. Each app's own graph already computed the gated view;
  # copy it across so every graph agrees on what each app's module scope contains.
  # Keyed on `other.graph.self`, NOT on the position in `apps` — they agree at both call sites
  # today, but nothing here enforces it, and a future "skip apps that contribute nothing" filter
  # would desynchronize them and silently copy raw entries back over gated ones.
  for other in apps
    a = other.graph.self
    gated = get(other.graph.enums, (a, ""), nothing)
    gated === nothing && continue
    for app in apps
      app.graph.self == a && continue          # its own entry is already the gated one
      app.graph.enums[(a, "")] = gated
    end
  end
  # `enum_aliases` needs no copy loop of its own (#512), and the asymmetry is worth stating so the
  # next reader does not "fix" it. A module scope is per-graph because it is GATED by what its own
  # app imported, which only that graph computed. An alias table is not gated by anything: it is
  # seeded from `scopes`, which every graph holds identically, so every graph already agrees on
  # every app's bindings. What keeps a binding from leaking is not which graph holds it — it is
  # `_lookup_enum` consulting only `scopes[1]`, the app the statement was written in.

  # A resolved base's scope index → its app key, for the multi-table-inheritance marker below. Keyed on
  # `graph.self` for the reason the loop above states.
  scope_app_key = Dict(a.graph.self => _django_app_key(a.label) for a in apps)

  for app in apps
    graph = app.graph
    # An app that contributes no table gets a line in the ARTIFACT, not just a console warning
    # (#70): whoever opens this file in six months and wonders where `access`' models went needs to
    # see it here. Only when the app was named — a single-app import has nothing to say this about.
    #
    # A proxy emits no table, but a relation to it is NOT degraded: it resolves to the proxy's
    # concrete parent (`index.by_proxy`), and the file shows it resolved a few lines below. So an app
    # whose proxies resolved says that instead of "nothing recognised, relations degraded" (#1181),
    # naming where each proxy landed. Any other relation into such an app (a proxy whose parent is not
    # in the import, say) still carries its own degrade marker at the field. The console warning
    # follows the same rule, and lives here rather than in the caller because only the index can tell.
    if app.label !== nothing && !any(c -> _is_emitted(graph.info[c.name]), graph.classes)
      app_key = _django_app_key(app.label)
      # `unique!`: a class name declared twice is reported once, below, and listed once here.
      resolved = unique!([(c.name, index.by_proxy[(app_key, lowercase(c.name))]) for c in graph.classes
                          if graph.info[c.name].proxy && haskey(index.by_proxy, (app_key, lowercase(c.name)))])
      if isempty(resolved)
        @warn "import: this app declares no importable model" app=app.label
        push!(Instructions, "# PormG: app '$(app.label)' contributed no model to this file — its " *
                            "models.py declares none the importer recognises. Any relation pointing " *
                            "into it is degraded below.")
      else
        push!(Instructions, "# PormG: app '$(app.label)' contributed no table to this file — its " *
                            "proxies share their parents' tables, and a relation to one resolves to " *
                            "its parent: " *
                            join(("'$(_django_class_label(app.label, n))' → '$(_django_ref_label(p))'"
                                  for (n, p) in resolved), ", ") * ".")
      end
    end
    # A class name defined twice at module level is pathological Python, but it used to emit TWO
    # `X = Models.Model(...)` assignments into one module: the file loads, the second silently wins,
    # and the first model is gone. `graph.index` already keeps the first definition for base
    # resolution; this keeps emission agreeing with it. Per app, not per run — two apps declaring the
    # same class name is a collision, handled by pass 1, not a duplicate definition.
    seen_names = Set{String}()

    for class in graph.classes
      class_name = class.name
      # Every report below NAMES this class with `class_label`, never `class_name` (#371). Two apps
      # of one project may each declare `Spectator`, and the generated file then holds `Core_spectator`
      # and `Access_spectator` — so a marker saying `on 'Spectator'` points at neither. Computed HERE,
      # before the index lookup, because the duplicate-declaration, proxy and MTI reports below all
      # `continue` before `entry` is bound.
      #
      # The rule, applied uniformly from here down: the class a report is ABOUT is app-qualified; a
      # name quoted because the source WROTE it — a base class, an enum, a field, `mti_parent` —
      # stays verbatim, because qualifying it would misquote the models.py.
      class_label = _django_class_label(app.label, class_name)
      ci = graph.info[class_name]

      # A class name declared twice at module level used to emit TWO `X = Models.Model(...)`
      # assignments into one module: the file loads, the second silently wins, and the first model is
      # gone. `graph.info` is memoized by NAME from the first definition, so the duplicate is never
      # classified on its own — which is why the test below is on the DUPLICATE'S OWN shape.
      #
      # Reporting is conditional on purpose. Two `class Foo(models.QuerySet)` blocks lose nothing that
      # reaches the schema, and a comment about a QuerySet in a module that never mentions it is
      # noise. But helper-first / model-second — a `QuerySet` and then the real model under one name —
      # loses a table, and the memoized kind says `:not_a_model`, so only the duplicate's own field
      # declarations reveal it.
      if class_name in seen_names
        if _is_emitted(ci) || _declares_fields(class)
          @warn "import: class name is declared more than once at module level; only the first declaration is used" class=class_label
          push!(Instructions, "# PormG: '$(class_label)' is declared more than once in this " *
                              "models.py — only the FIRST declaration is used here. Python binds the " *
                              "last one, so this may not be the class you expect.")
        end
        continue
      end
      push!(seen_names, class_name)

      # ── Classes that produce no table ──────────────────────────────────────────────────────────
      # A skipped model has no declaration for a marker to sit above, so the marker becomes a
      # standalone comment in the generated module. That is the #70 convention applied one level up:
      # the artifact itself shows what is missing, instead of the gap living only in a console warning
      # the reader of the file will never see.
      if ci.kind === :not_a_model && ci.ancestry_lost
        # NOT silent, unlike its neighbours below. Every base is unresolvable and the body declares
        # no column, so this is either a helper or a model whose every field lives in a base the
        # importer cannot see — and nothing in the source separates the two. Skipping was the right
        # call and saying nothing was not: a real model then left no trace anywhere.
        @warn "import: class skipped — no resolvable base and no field of its own" class=class_label bases=join(ci.unresolved, ", ")
        push!(Instructions, "# PormG: class '$(class_label)' inherits " *
                            join(("'$(b)'" for b in ci.unresolved), ", ") *
                            _bound_module_note(graph, ci.unresolved) *
                            ", and declares no field of its own — not imported. If it is a model, " *
                            "its columns all come from that base: " * _resolve_base_advice(app.label) *
                            _declaring_apps_hint(graph, [(b, graph.self) for b in ci.unresolved]))
        continue
      elseif ci.kind === :not_a_model || ci.kind === :abstract
        continue                       # a QuerySet/Manager/Form/enum/helper, or a base — silent
      end

      if ci.proxy
        @warn "import: proxy model shares its parent's table; not imported" class=class_label
        push!(Instructions, "# PormG: model '$(class_label)' is a Django proxy (Meta.proxy = True) — " *
                            "not imported, because it has no table of its own.")
        continue
      elseif ci.kind === :mti
        @warn "import: Django multi-table inheritance has no PormG equivalent; model not imported" class=class_label parent=ci.mti_parent
        # The base is quoted as written; the column is Django's `<parent model_name>_ptr_id`, which
        # comes from the class the base RESOLVED to, so an alias (`Driver as RacingDriver`) does not
        # name a `racingdriver_ptr_id` Django never created (#1180). A proxy parent is followed to its
        # concrete model first, as Django's `ModelBase` does (`base._meta.concrete_model`).
        (pscope, pclass) = ci.mti_parent_ref
        concrete = get(index.by_proxy, (get(scope_app_key, pscope, ""), lowercase(pclass)), nothing)
        ptr_class = concrete === nothing ? pclass : concrete.class
        push!(Instructions, "# PormG: model '$(class_label)' inherits the concrete model " *
                            "'$(ci.mti_parent)' (Django multi-table inheritance) — not imported. " *
                            "Django keys the child table on a '$(lowercase(ptr_class))_ptr_id' " *
                            "one-to-one to the parent, which PormG cannot express.")
        continue
      end

      # Pass 1 walked the same classes through the same predicate, so this lookup cannot miss. If it
      # ever does, the generated file would carry FKs naming a binding it does not define — fail here,
      # where the cause is one function away, rather than at the user's `set_models`.
      entry = get(index.by_ref, (_django_app_key(app.label), lowercase(class_name)), nothing)
      entry === nothing && throw(InvalidMigrationError(
        "import: internal — class '$(class_label)' is being emitted but was not indexed. This is a " *
        "PormG bug; please report it with the models.py that triggered it."))

      # `# PormG:` lines to emit directly above this model's declaration.
      markers = String[]

      # An abstract base declared elsewhere (`from core.models import TimeStampedModel`) cannot be
      # merged, so the model is imported WITHOUT its columns. Skipping instead would re-create the
      # vanishing-model bug this issue exists to close; importing with a loud marker keeps the table
      # and names exactly what is absent. Importing the defining app alongside this one resolves it —
      # which is what the multi-app arity is for.
      # Walked over the ABSTRACT ANCESTORS too, not just this class's own base list: an abstract base
      # with an unresolvable base of its own loses columns identically, and it emits nothing to hang a
      # marker on, so its gap would otherwise reach the file unannounced.
      unresolved_bases = _inherited_unresolved(graph, class)
      if !isempty(unresolved_bases)
        for (b, _) in unresolved_bases
          @warn "import: base class is not defined in this file; any fields it declares are missing from the imported model" class=class_label base=b
        end
        push!(markers, "# PormG: model '$(class_label)' inherits " *
                       join(("'$(b)'" for (b, _) in unresolved_bases), ", ") *
                       ", not defined in " *
                       (app.label === nothing ? "this file" : "any app of this import") *
                       " — any fields declared there are MISSING below. Add them by hand, or " *
                       (app.label === nothing ?
                         "pass every app of the project as \"<app_label>\" => \"<models.py>\" pairs " *
                         "so a base in another app is merged." :
                         "add the app that defines them to the pair list.") *
                       _declaring_apps_hint(graph, unresolved_bases))
      end

      # Django would hand this model its abstract base's `db_table`, giving every child of that base
      # the same physical table. Refused deliberately (see `_effective_meta`) — and reported, because
      # a silently different table name is the defect this issue is about.
      db_table_base = _abstract_db_table_base(graph, class)
      if db_table_base !== nothing
        @warn "import: db_table on an abstract base is not inherited; the child keeps its own derived table name" class=class_label base=db_table_base
        push!(markers, "# PormG: abstract base '$(db_table_base)' declares Meta.db_table — NOT " *
                       "inherited by '$(class_label)', because that would point every child of " *
                       "'$(db_table_base)' at one table. Declare db_table on this model if it really " *
                       "shares that table.")
      end

      # Abstract bases merge by CONCATENATION, ancestors first: process_class_fields! writes into a
      # Dict, so the last write wins and the child overrides its parents for free. Each statement
      # carries the `(app, class)` it was WRITTEN in (#402) — the child's own body is tagged with
      # this app and this class; a merged one keeps its ancestor's.
      class_content = vcat(_inherited_statements(graph, class),
                           [((graph.self, class_name), s) for s in class.body])

      # One scope list per distinct owner, not per statement: `_enum_scopes` walks the ancestor
      # graph, and a class's statements come from a handful of owners at most.
      enum_scope_map = Dict{Tuple{Int, String}, Vector{Tuple{Int, String}}}()
      for (owner, _) in class_content
        haskey(enum_scope_map, owner) ||
          (enum_scope_map[owner] = _enum_scopes(graph, owner[1], owner[2]))
      end

      # Initialize fields_dict
      fields_dict = Dict{Symbol, Any}()
      # Filled by `process_class_fields!`, emitted after the relation pass below (#1041).
      subclass_notes = OrderedDict{Symbol, Any}()

      # Process fields separately
      # `class_name` and `class_label` both go down, and they are not interchangeable: the first is
      # the enum scope key, the second is what the reports NAME (#371). See `process_class_fields!`.
      declared_pk, unsupported_pk, unsupported_fields, ignored_fields =
        process_class_fields!(fields_dict, class_content, class_name,
                              _inherits_auth_user(graph, class), autofields_ignore,
                              parameters_ignore, markers, graph.enums,
                              enum_scope_map; class_label = class_label,
                              strict_fields = strict_fields,
                              enum_aliases = graph.enum_aliases,
                              own_owner = (graph.self, String(class_name)),
                              consts = graph.scopes,
                              subclass_notes = subclass_notes)

      # Django's implicit `id`, added only when nothing claimed the key — DERIVED, per field, from
      # what was built and from what the models.py declared, never tracked with a class-wide flag
      # (#369). Such a flag desynchronized from `fields_dict` in both directions: the `AbstractUser`
      # branch set it before a single field had been read, so a user table declaring its own key got
      # a SECOND primary key; and it stayed set when a class overrode a `primary_key=True` field
      # inherited from an abstract base with a plain one — legal Django — leaving a model with no key
      # and no `id` either.
      #
      # BOTH readings are needed, and they disagree in opposite directions:
      #   - the built field alone misses `ref_code = models.IntegerField(primary_key=True)`, because
      #     most PormG field types do not take `primary_key`, so it is dropped before they are built
      #     (#1333) and they construct with `false` — and injecting
      #     `id` there would name a column the Django table does not have;
      #   - the declaration alone misses `ref_code = models.AutoField()`, which declares nothing but
      #     builds a field that IS the key, because the `IDField` it maps to (DJANGO_AUTO_KEY_TYPES,
      #     below) defaults `primary_key = true`.
      # `get_model_pk_field`, which reads this model downstream, sees only the first.
      #
      # `unsupported_pk` is a THIRD reading, and it disagrees with both of the above in the same
      # direction: a `ref_code = models.FilePathField(primary_key=True)` builds nothing and
      # declares nothing this function can see, yet Django's table is keyed on that column all the
      # same. Substituting `id` there would name a column that table has not got — the very defect
      # the two readings above exist to prevent, reached through #410's new skip path.
      built_pk = any(f -> f.primary_key, values(fields_dict))
      if !built_pk && isempty(declared_pk) && isempty(unsupported_pk)
          # #400: the implicit `id` is an ADDITION, never a replacement. `fields_dict` is a Dict, so
          # the plain assignment this used to be clobbered a column the class had declared under that
          # name — silently, with the declared type gone from the artifact and nothing saying so. It
          # was the last silent column loss left in this importer, and it broke the one promise the
          # whole file is built on.
          #
          # Django rejects the shape itself (`models.E004`: "'id' can only be used as a field name if
          # the field also sets 'primary_key=True'"), so it cannot come from a project that passes
          # `manage.py check` — but hand-edited, legacy and partially-migrated `models.py` files are
          # exactly the input this importer exists to read, and it cannot validate them.
          #
          # The declared column WINS, consistent with #369's rule for a declared key PormG cannot
          # express: report the gap, never destroy a column to paper over it. That leaves the model
          # with no primary key, which is not a soft outcome — hence the same consequences spelled
          # out in the `lost_pk` marker below.
          #
          # "Is the name taken" is asked of the CLASS, not of `fields_dict`. The two answers differ:
          # #410 skips a column whose type PormG cannot build, so `id = models.SmallIntegerField()`
          # CLAIMS the name and leaves the dict untouched. A `haskey` test alone called that free and
          # wrote an `IDField` over it — this very clobber, one skip path along, and with the field's
          # own marker already in the file saying that column was not imported.
          #
          # `autofields_ignore` is the third way the name can be taken (#428), and the last one the
          # guard could not see. The caller asked for that TYPE to be dropped; substituting a BIGINT
          # auto key under the dropped column's name is a second thing they never asked for, and it
          # is the more dangerous half — the column it mis-types is the one every query reads.
          skipped_id = :id in unsupported_fields
          ignored_id = :id in ignored_fields
          # `id_built` is tested FIRST, and that order is load-bearing rather than stylistic. The
          # three conditions are not mutually exclusive, and only `id_built` is a statement about the
          # ARTIFACT — the other two are statements about a claim. `haskey && skipped_id` happens to
          # be unreachable, because #410's branch `delete!`s the key it skips; `haskey && ignored_id`
          # is entirely reachable, because the `autofields_ignore` branch does not delete. An
          # abstract base that builds `id` and a child that declares an ignored `id` hits exactly
          # that, and testing the claims first printed "that column is not imported at all" directly
          # above the column, as `BigIntegerField`.
          id_built = haskey(fields_dict, :id)
          if id_built || skipped_id || ignored_id
            @warn "import: a class-declared field named 'id' is not the primary key; no implicit id was substituted and this model has none" class=class_label declared_id_imported=id_built dropped_by=(id_built ? "" : skipped_id ? "unimplemented type" : "autofields_ignore")
            push!(markers, "# PormG: '$(class_label)' declares a field named 'id' that is NOT its " *
                           "primary key. Django's implicit `id` was NOT substituted for it — " *
                           (id_built ?
                              "that would silently destroy the declared column below. " :
                            skipped_id ?
                              "that column is not imported at all (its Django type has no PormG " *
                              "counterpart; see the marker above), and claiming a BIGINT " *
                              "auto-increment key in its place would mis-type the one column " *
                              "every query reads. " :
                              "that column is not imported at all — its Django type is in this " *
                              "import's `autofields_ignore`, so you asked for it to be dropped. " *
                              "Dropping it is not the same request as replacing it with a BIGINT " *
                              "auto-increment key, which would mis-type the one column every query " *
                              "reads. Remove that type from `autofields_ignore` to import the " *
                              "column, or declare the key here by hand. ") *
                           "This model therefore has NO primary key, which leaves it unusable by " *
                           "anything that needs one: a ManyToManyField pointing at it makes the " *
                           "WHOLE generated file fail to load, and a ForeignKey pointing at it " *
                           "loads and is silently wrong. Declare the real key by hand — mark this " *
                           "column `primary_key = true` if that is what the table does." *
                           # The E004 sentence is FALSE only where the `id` column is absent because
                           # the caller dropped its type. `id = models.CharField(max_length=10,
                           # primary_key=True)` is a models.py Django accepts; it reaches this branch
                           # only because the caller dropped `CharField`, and telling them their
                           # project never passed `manage.py check` sends them after a problem that
                           # is not there. When a column named `id` IS emitted — an ancestor built it
                           # and the child's redeclaration was ignored — this is the E004 shape after
                           # all, so the sentence belongs.
                           (ignored_id && !id_built ? "" :
                              " (Django rejects this shape itself, models.E004, so it can only " *
                              "reach here from a models.py that never passed `manage.py check`.)"))
          else
            fields_dict[:id] = Models.IDField()
          end
      end

      # Declared keys that did NOT survive into a built one — the field type refused `primary_key`
      # and the column came through plain. Tested per declaration rather than as "no key was built",
      # because a class can lose one key and still have another: PormG then keys the model on a
      # different column from the one Django keys its table on, and that disagreement is exactly as
      # worth reporting as having no key at all.
      lost_pk = sort(String[String(k) for k in declared_pk
                            if !(haskey(fields_dict, k) && fields_dict[k].primary_key)])
      if !isempty(lost_pk)
        @warn "import: a declared primary key is a field type PormG cannot key on; the column is imported without it" class=class_label fields=join(lost_pk, ", ") model_still_has_a_key=built_pk
        push!(markers, "# PormG: '$(class_label)' declares its primary key on " *
                       join(("'$(f)'" for f in lost_pk), ", ") *
                       " — a field type PormG cannot make a primary key (only IDField, CharField, " *
                       "UUIDField, ForeignKey and OneToOneField can), so the column is " *
                       "imported WITHOUT it. " *
                       (built_pk ?
                          "Another field on this model is a primary key, so PormG keys it on that " *
                          "one while Django keys the table on the column above — they disagree." :
                          "This model therefore has NO primary key. No `id` was substituted, " *
                          "because Django's table has no such column — but that leaves the model " *
                          "unusable by anything that needs a key: a ManyToManyField pointing at it " *
                          "makes the WHOLE generated file fail to load, and a ForeignKey pointing " *
                          "at it loads and is silently wrong.") *
                       " Re-declare the key by hand: an integer key as IDField(generated = false), " *
                       "a text key as a CharField/UUIDField primary key.")
      end

      # Rewrite every relation target to the BINDING of the model it names, before the model is
      # built — degrading a field is a plain replace/`delete!` on this Dict, and `field_names` is
      # then computed once from the final set.
      _resolve_relation_targets!(fields_dict, entry, index, strict_relations, markers)

      # The custom-field-class notes (#1041), now that the relation pass has had its say: a note is
      # emitted only for a column that is still there with the type it was built as. A dropped
      # ManyToMany or a ForeignKey degraded to a plain column has its own marker, and "imported as
      # ForeignKey" beside it would contradict it.
      # Each note is remembered by its field, because `_pin_m2m_join_columns!` can still drop a
      # ManyToMany after this (#1140); the render loop applies the same rule again then.
      noted_fields = Dict{String, String}()
      for (key, (n, built)) in subclass_notes
        (haskey(fields_dict, key) && typeof(fields_dict[key]) === built) || continue
        _emit_subclass_note!(markers, class_label, n)
        noted_fields[String(key)] = n[1]
      end

      # Collect all create instructions
      # THE symmetric half of the index guard above, and the more dangerous direction (#346). Pass 1
      # handed this class a binding, so every ForeignKey to it was rewritten to that binding; if pass
      # 2 then emits nothing, the generated file references a binding it does not define and
      # `set_models` throws in the consuming app, pointing at the wrong model.
      #
      # A TRIPWIRE, not a live guard: the one path that reached it — `autofields_ignore` claiming a
      # `primary_key=True` field and then dropping the column, leaving `fields_dict` empty — is fixed
      # at its root in the field loop, so mutation testing confirms this line is now unreachable and
      # deleting it fails nothing. It stays because the failure it catches is silent in the artifact
      # and only surfaces in the consuming app, and because `fields_dict` gains contributors over
      # time (inherited statements, synthetic keys, degraded relations) — any of which could empty it
      # again. A hard error rather than a marker: there is no such thing as a table with no columns,
      # so reaching this means the two passes disagree, and that has to be loud.
      #
      # #410 gave it reachable, non-internal paths, so the message forks. A class can now empty
      # `fields_dict` two ways, and both are the caller's models.py rather than a PormG bug: its only
      # field is an unimplemented type that declared `primary_key=True`, or its only field is an
      # unimplemented type NAMED `id` — either way the column is skipped and the implicit `id` that
      # would have saved the model is correctly suppressed. Accusing PormG of an internal bug there
      # sends the reader hunting in the wrong repository.
      #
      # Forked on `unsupported_fields`, not `unsupported_pk`: the second shape leaves the latter
      # empty and would otherwise land on the "PormG bug" text.
      #
      # #428 RE-OPENS the original path, and adds a third arm. The comment above records that the
      # `autofields_ignore` route was "fixed at its root in the field loop" — it was, by never
      # letting an ignored field claim the primary key (#346), which left the implicit `id` free to
      # save the model. Now that an ignored field claims its NAME, a class whose every column the
      # caller dropped empties `fields_dict` again, with `unsupported_fields` empty: exactly the
      # shape that lands on "This is a PormG bug". It is not one — it is the caller's own
      # `autofields_ignore` argument, and that is what the message has to say.
      #
      # Ordered unimplemented-type first: when both sets are non-empty the type PormG cannot build is
      # the surprising half, and the ignore list is already visible in the caller's own call. The
      # second arm asks `:id in ignored_fields`, not `!isempty(ignored_fields)`, because that is the
      # exact shape #428 creates and the only one whose message is true — an ignored field that is
      # not `id` never suppresses the implicit key, so it cannot empty the model on its own.
      # Anything else still falls through to the internal-bug text, unchanged.
      #
      # It still aborts: there is no honest degrade for a model with zero addressable columns, and
      # every relation pointing at it was already rewritten to a binding this file would not define.
      if isempty(fields_dict)
        throw(!isempty(unsupported_fields) ?
          InvalidMigrationError(
            "import: '$(_django_ref_label(entry))' has no column left to emit. At least one of " *
            "its fields uses a Django field type PormG does not implement, and no implicit `id` " *
            "could be substituted for the gap: the class either keys its table on one of those " *
            "columns or declares `id` as one of them. If it declares other fields, they were " *
            "dropped for reasons of their own — the warnings above name every one that did not " *
            "survive. A model with no column cannot be emitted, and any relation pointing at it " *
            "would name a binding this file does not define. Declare the missing columns by hand.") :
          :id in ignored_fields ?
          InvalidMigrationError(
            "import: '$(_django_ref_label(entry))' has no column left to emit. It declares a field " *
            "named `id` whose Django type is in this import's `autofields_ignore` " *
            "($(join(autofields_ignore, ", "))), so that column was dropped at your request and no " *
            "implicit `id` could be substituted for it — inventing a BIGINT auto-increment key " *
            "under that name would mis-type it. Nothing else this class declares produced a column " *
            "either; the warnings above name every field that did not survive, and not all of them " *
            "are necessarily the ignore list's doing. A model with no column cannot be emitted, " *
            "and any relation pointing at it would name a binding this file does not define. " *
            "Remove a type from `autofields_ignore`, or exclude this class from the import.") :
          InvalidMigrationError(
            "import: internal — '$(_django_ref_label(entry))' was indexed but has no field to " *
            "emit, so any relation pointing at it would name a binding this file does not define. " *
            "This is a PormG bug; please report it with the models.py that triggered it."))
      end
      # `entry.name`, not `class_name`: a cross-app collision or a `binding_overrides` entry may
      # have renamed this model. `class_name` stays the source of every DJANGO-derived name below
      # (the table, the join columns), because those follow the Python class, not our handle.
      # `class_label` is the third spelling and does neither job — it only NAMES this class in a
      # report (#371), and like `class_name` it follows the Python class, so a renamed model is
      # still reported under the name its models.py actually uses.
      model = Models.Model(entry.name, fields_dict)
      meta_options = _effective_meta(graph, class)

      # `Meta.db_table` is ABSOLUTE in Django — it overrides the derived name, and it overrides a
      # configured app label too. Applied first so `_django_physical_table` below sees it.
      if haskey(meta_options, "db_table")
        dt = _meta_string_literal(meta_options["db_table"])
        if dt === nothing || isempty(dt)
          @warn "import: Meta.db_table is not a non-empty string literal; ignored" class=class_label value=meta_options["db_table"]
          push!(markers, "# PormG: Meta.db_table on '$(class_label)' is not a string literal — " *
                         "ignored; the table name below is derived from the class name.")
        else
          Models._apply_db_table!(model, dt)
        end
      end

      # `Meta.managed = False` (#741) carries over as the same option: a model PormG queries but never
      # migrates. Inherited from an abstract base, as in Django (`_META_KEYS_NOT_INHERITED` does not
      # list it). Only the two literals are honoured — anything else (a setting, an expression) cannot
      # be decided here, and guessing `False` would hide a table from the planner, so the model stays
      # managed and the generated file says so.
      if haskey(meta_options, "managed")
        managed = parse_value(meta_options["managed"])
        if managed isa Bool
          Models._apply_managed!(model, managed)
        else
          @warn "import: Meta.managed is not True or False; ignored" class=class_label value=meta_options["managed"]
          push!(markers, "# PormG: Meta.managed on '$(class_label)' is not True or False — ignored; " *
                         "the model below is managed. Add `managed = false` by hand if it should not be.")
        end
      end

      # The physical table, resolved HERE and nowhere else (#346). `Model_to_str` renders whatever
      # `db_table` the model carries and derives nothing of its own, so this is the single place
      # an app label becomes a table name — and the M2M pin below reads the result rather than
      # re-deriving it.
      physical_table = _django_physical_table(model, app.label, class_name, entry.name)
      physical_table === nothing || Models._apply_db_table!(model, physical_table)

      # Pin the join table of every AUTO-DERIVED ManyToManyField (#345). Django names it
      # `<owning model's db_table>_<field>` (`ManyToManyField._get_m2m_db_table`, which reads
      # `opts.db_table`); PormG's `_many_to_many_table_name` derives `<logical model>_<field>`
      # with the app label stripped, so on a prefixed app the two have never agreed and PormG
      # addressed a table Django did not create.
      #
      # Only when a table is pinned: without an app label the app is unknown, `model_table_name`
      # falls back to the logical name, and pinning that would freeze PormG's own derivation as if
      # it were Django's. A `db_table=` written on the field in the Django source is authoritative
      # and left alone — same precedence as `Meta.db_table` above.
      #
      # `through` fields are skipped because Django ignores `db_table` entirely when a through
      # model is given: the join table IS the through model's table. Emitting one anyway is inert
      # today (`_relation_from_many_to_many` overwrites it) but writes a false claim into the
      # artifact.
      if Models.model_has_db_table(model)
        owner_table = Models.model_table_name(model)
        for (field_name, field) in model.fields
          Models.is_many_to_many_field(field) || continue
          field.db_table === nothing || continue
          field.through === nothing || continue
          field.db_table = string(owner_table, "_", field_name)
        end
      end

      # The built model is stashed on its index entry so the join-COLUMN pass below can consult
      # both ends of every ManyToManyField. A column depends on the TARGET's primary key, and the
      # target may not be built yet when its owner is — which is the whole reason that pass is
      # deferred until every model exists.
      entry.model = model

      # Composite uniqueness from BOTH Django spellings (#19, #341). Each constraint is validated
      # on its own so one bad entry cannot take the others with it — which is what the coarse
      # try/catch around the whole apply used to do.
      constraints = Models.UniqueConstraint[]
      if haskey(meta_options, "unique_together")
        try
          append!(constraints, parse_meta_unique_together(meta_options["unique_together"], fields_dict, class_label, markers))
        catch e
          @warn "import: could not parse unique_together; skipping" class=class_label exception=e
          push!(markers, "# PormG: Meta.unique_together on '$(class_label)' could not be read — dropped.")
        end
      end
      checks = Tuple{Models.CheckConstraint, String}[]
      if haskey(meta_options, "constraints")
        uq, checks = _parse_meta_constraints(meta_options["constraints"], fields_dict, class_label, markers)
        append!(constraints, uq)
      end
      for c in constraints
        # #934: a partial or functional one is labelled by its text — it may name no field at all.
        clabel = isempty(c.expressions) ? c.fields : c.expressions
        # The same duplicate-declaration collapse the index loop below does, for the same reason:
        # `unique_together = (('a','b'), ('a','b'))` — a copy-paste in a real models.py — derives ONE
        # index name twice, and the planner then refuses the model with advice ("give each a distinct
        # name") that cannot be followed. The generated file loads and is unmigratable.
        if any(p -> p.fields == c.fields && p.name == c.name && p.expressions == c.expressions &&
                    p.condition == c.condition, _existing_unique_constraints(model))
          @warn "import: duplicate unique constraint; keeping one" class=class_label fields=clabel
          push!(markers, "# PormG: a duplicate constraint over ($(_one_line(join(clabel, ", "), 200))) on " *
                         "'$(class_label)' was dropped — the same constraint is declared twice.")
          continue
        end
        # #934: a partial or functional one cannot lose its name — a derived one could not say what
        # its text holds — so a claimed name drops it, as for a text-holding Index.
        if Models._unique_holds_text(c) && c.name in taken_index_names
          @warn "import: constraint name is already claimed in this import; the constraint needs its own" name=c.name class=class_label
          push!(markers, "# PormG: a constraint over ($(_one_line(join(clabel, ", "), 200))) on '$(class_label)' " *
                         "was dropped — its name '$(_one_line(c.name))' is claimed by another declaration in " *
                         "this import, and a partial or functional constraint cannot take a derived name. " *
                         "Declare it by hand under a name of its own.")
          continue
        end
        # An explicit name reused across models is a silent no-op at migration time; surrender it and
        # let PormG derive one per table. See `_claim_index_name!`.
        kept = _claim_index_name!(taken_index_names, c.name, markers, class_label, "constraint", clabel)
        kept === c.name || (c = Models.UniqueConstraint(fields = c.fields, name = kept))
        try
          Models._apply_unique_constraints!(model, vcat(_existing_unique_constraints(model), [c]))
          Models._unique_holds_text(c) &&
            _note_django_text_index!(markers, class_label, c.name, isempty(c.expressions) ? :partial : :functional)
        catch e
          # A declaration that never lands must not burn its name for every later model.
          kept === nothing || delete!(taken_index_names, kept)
          @warn "import: could not apply a unique constraint; skipping it" class=class_label fields=clabel exception=e
          push!(markers, "# PormG: a constraint over ($(_one_line(join(clabel, ", "), 200))) on '$(class_label)' " *
                         "was dropped — $(replace(sprint(showerror, e), "\n" => " "))")
        end
      end
      # The translated CHECKs (#768), after the uniques because a CHECK name must be unique among
      # all of the model's constraints. `_apply_check_constraints!` REPLACES the list, so each one is
      # applied together with those already kept — a duplicate name drops that CHECK, not its siblings.
      kept_checks = Models.CheckConstraint[]
      for (c, el) in checks
        try
          Models._apply_check_constraints!(model, vcat(kept_checks, [c]))
          push!(kept_checks, c)
          # Said only once it has landed, so a CHECK dropped below never also reads as imported.
          if occursin(r"\bviolation_error_(?:message|code)\s*=", el)
            push!(markers, "# PormG: CheckConstraint '$(_one_line(c.name))' on '$(class_label)' was " *
                           "imported without its violation_error_message / violation_error_code — those " *
                           "only change Django's Python-side error, and PormG has no equivalent.")
          end
        catch e
          e isa ModelDefinitionError || rethrow()
          _drop_constraint!(markers, class_label, el, replace(sprint(showerror, e), "\n" => " "))
        end
      end

      # Composite indexes from BOTH Django spellings (#347), the non-unique mirror of the block
      # above. `single` carries the one-column entries, which are `db_index = true` on the field
      # rather than a `Models.Index` — an exact translation, so nothing is reported for them.
      indexes = Models.Index[]
      single_column_indexes = String[]
      if haskey(meta_options, "indexes")
        ix, sc = _parse_meta_indexes(meta_options["indexes"], fields_dict, class_label, markers)
        append!(indexes, ix); append!(single_column_indexes, sc)
      end
      if haskey(meta_options, "index_together")
        ix, sc = _parse_meta_index_together(meta_options["index_together"], fields_dict, class_label, markers)
        append!(indexes, ix); append!(single_column_indexes, sc)
      end
      for ix in indexes
        # `Meta.indexes` and `Meta.index_together` can declare the SAME index — Django's own
        # index_together → indexes deprecation migration produces exactly that intermediate state,
        # and so does a `Meta.indexes` that simply repeats itself. Two identical unnamed declarations
        # derive ONE index name, which the planner then rejects with advice ("give each a distinct
        # name") that cannot be followed: there is no name to change, only a declaration to delete.
        # The generated file would load and be unmigratable. Collapse it here, where the Django
        # source is still in view to name in the report.
        if any(p -> Models._index_shape(p) == Models._index_shape(ix) && p.name == ix.name, _existing_indexes(model))
          @warn "import: duplicate index declaration; keeping one" class=class_label index=Models._index_label(ix)
          push!(markers, "# PormG: a duplicate index over $(_one_line(Models._index_label(ix), 200)) on " *
                         "'$(class_label)' was dropped — the same index is declared twice " *
                         "(Meta.indexes and Meta.index_together can overlap).")
          continue
        end
        if ix.name !== nothing && ix.name in taken_index_names &&
           (Models._index_holds_text(ix) || any(!isnothing, ix.opclasses) || !isempty(ix.include))
          @warn "import: index name is already claimed in this import; the index needs its own" name=ix.name class=class_label
          push!(markers, "# PormG: an index over $(_one_line(Models._index_label(ix), 200)) on '$(class_label)' " *
                         "was dropped — its name '$(_one_line(ix.name))' is claimed by another declaration in " *
                         "this import, and a functional, partial, covering or operator-class index cannot take a derived " *
                         "name. Declare it by hand under a name of its own.")
          continue
        end
        kept = _claim_index_name!(taken_index_names, ix.name, markers, class_label, "index",
                                  isempty(ix.expressions) ? ix.fields : ix.expressions)
        try
          # Inside the guard (#29): an index naming an opclass cannot lose its name — the constructor
          # refuses it — so a clash reports that one index instead of aborting the import.
          kept === ix.name || (ix = Models._index_renamed(ix, kept))
          Models._apply_indexes!(model, vcat(_existing_indexes(model), [ix]))
          Models._index_holds_text(ix) &&
            _note_django_text_index!(markers, class_label, ix.name, isempty(ix.expressions) ? :partial : :functional)
        catch e
          # A declaration that never lands must not burn its name for every later model.
          kept === nothing || delete!(taken_index_names, kept)
          @warn "import: could not apply an index; skipping it" class=class_label index=Models._index_label(ix) exception=e
          push!(markers, "# PormG: an index over $(_one_line(Models._index_label(ix), 200)) on '$(class_label)' " *
                         "was dropped — $(replace(sprint(showerror, e), "\n" => " "))")
        end
      end
      for col in unique(single_column_indexes)
        f = get(model.fields, col, nothing)
        if f === nothing
          # Unreachable in practice — `col` was resolved against the same dict the model was built
          # from — but reporting "this field type has no db_index option" for a MISSING field would
          # name the wrong cause.
          @warn "import: single-column index names a field the model does not carry; dropped" class=class_label field=col
          push!(markers, "# PormG: a single-column index on '$(class_label)'.$(col) was dropped — " *
                         "that field is not on the imported model.")
        elseif hasproperty(f, :primary_key) && getproperty(f, :primary_key) === true
          # A primary key already carries an index on both backends, so Django's index on it is
          # REDUNDANT, not lost — nothing to report. It also must not fall through: `sIDField` is
          # the one IMMUTABLE field struct (src/models/fields.jl) and it does carry `db_index`, so
          # the assignment below raises a raw `setfield!` ErrorException that nothing catches — one
          # legal `Meta.indexes = [Index(fields=['id'])]` used to abort the entire import with no
          # marker, no warning and no models file.
          @debug "import: single-column index on a primary key is redundant; the key is already indexed" class=class_label field=col
        elseif ismutable(f) && hasproperty(f, :db_index) &&
               :db_index in Models._accepted_field_kwargs(chopprefix(string(nameof(typeof(f))), "s"))
          f.db_index = true
        else
          # `PasswordField` has a `db_index` slot but excludes the keyword (src/models/fields.jl), so
          # setting the slot would write `PasswordField(db_index=true)` into a models file that
          # then refuses to load (#1333). Any future immutable field type lands here too rather
          # than raising.
          @warn "import: single-column index maps to db_index, which this field cannot carry; dropped" class=class_label field=col
          push!(markers, "# PormG: a single-column index on '$(class_label)'.$(col) was dropped — " *
                         "that field type has no db_index option.")
        end
      end

      # Every remaining Meta option is REPORTED. An unrecognised key is a typo or a Django option
      # this importer has not met, and neither is safe to pass over quietly. Sorted so the
      # generated file is byte-stable across runs.
      for k in sort(collect(keys(meta_options)))
        k in _META_OPTIONS_CONSUMED && continue
        reason = get(_META_OPTION_REASONS, k, nothing)
        if reason === nothing
          @warn "import: unrecognised Meta option; dropped" option=k class=class_label
          push!(markers, "# PormG: Meta.$(k) on '$(class_label)' is not recognised — dropped.")
        else
          @warn "import: Meta option has no PormG equivalent; dropped" option=k class=class_label reason=reason
          push!(markers, "# PormG: Meta.$(k) on '$(class_label)' — dropped: $(reason).")
        end
      end

      # Rendering is DEFERRED, but its slot in the file is claimed now, so models and the
      # standalone `# PormG:` comments around them keep source order. `_pin_m2m_join_columns!`
      # below still has models to mutate, and it needs every one of them to exist first.
      push!(Instructions, "")
      push!(pending_renders, (length(Instructions), model, copy(markers), noted_fields))

    end
  end

  # Every model exists now, so both ends of every ManyToManyField are readable. A field whose join
  # column PormG cannot name is dropped, with a marker (#1140).
  undeclarable = _pin_m2m_join_columns!(index)
  # …and a `through=` ManyToMany whose end PormG would name from an unloadable class name (#1198).
  unpinnable = _pin_through_join_keys!(index)
  # …and both ends of every key: a managed model's key into an unmanaged one loses its constraint (#741).
  unconstrained = _unconstrain_keys_into_unmanaged!(index)
  # …and every key's reverse accessor: a derived name `set_models` refuses gets a loadable one (#1174).
  # After the ManyToMany pass, because a field it dropped no longer counts in a group.
  pinned_accessors = _pin_unloadable_reverse_accessors!(index, render_settings)

  # Rendered in the order the slots were claimed, which is the order the models were built — so the
  # shared `taken_bindings` / `taken_names` sets see the same sequence they would have seen inline.
  #
  # The FILE's order comes from the slots, not from this loop, so reversing it is an equivalent
  # mutation today: pass 1 already made every binding unique, which makes `Model_to_str`'s own dedup
  # a no-op and leaves nothing for sequence to change. It stops being equivalent the moment two
  # emitted names differ only in case — distinct bindings, one positional name — where `taken_names`
  # does fire and the winner depends on who is rendered first. Keeping build order costs nothing and
  # keeps that outcome matching the file the reader sees.
  for (slot, model, markers, noted_fields) in pending_renders
    # A custom-class note for a field the pin pass dropped would contradict its drop marker (#1041).
    gone = Set(note for (key, note) in noted_fields if !haskey(model.fields, key))
    markers = vcat(filter(m -> !(m in gone), markers),
                   get(undeclarable, model, String[]), get(unpinnable, model, String[]),
                   get(unconstrained, model, String[]),
                   get(pinned_accessors, model, String[]))
    # #1043: the short form — this file is regenerated from `models.py`, never edited by hand, so a
    # binding that is renamed carries its name with it. `inspectdb` keeps the explicit name.
    rendered = Models.Model_to_str(model; taken_bindings=taken_bindings, taken_names=taken_names,
                                   omit_derived_name=true)
    Instructions[slot] = isempty(markers) ? rendered : join((_marker_line(m) for m in markers), "\n") * "\n" * rendered
  end

  generate_models_from_db(file, Instructions, render_settings, path=model_path)
end

# Resolve the config, then the render-only Settings that `output_path`/`django_prefix` override
# without mutating it, then the output path — the preamble both arities share. Returns `nothing` when
# the config key does not exist (both methods then return early, as before).
function _django_render_settings(db::String, output_path::Union{Nothing, String},
                                 django_prefix::Union{Nothing, String, Missing})
  settings::Union{Nothing, PormGSettings} = nothing
  try
    settings = Configuration.get_settings(db)
  catch e
    @error("The database $(db) does not exists in the config")
    return nothing
  end
  # `db` is the config key used to resolve Settings; by default the output directory and app label
  # come from that config (matching import_models_from_postgres). When importing a *foreign* Django
  # app staged elsewhere, `output_path`/`django_prefix` override those without mutating the shared
  # config — a throwaway render-only Settings (no DB connection) carries the overrides.
  # `django_prefix === missing` inherits the config's prefix; `nothing` emits unprefixed tables; a
  # String forces that prefix.
  #
  # #683: only the default output directory needs a folder-backed `db`. An explicit `output_path` is
  # a real folder, so a dynamic `db` stays usable for its prefix. Checked before the throwaway
  # Settings below, which would drop the `dynamic` flag while keeping the label as its folder.
  output_path === nothing && Configuration._require_folder_backed(settings, "import_models_from_django")
  return output_path === nothing && django_prefix === missing ? settings :
    Configuration.Settings(
      db_def_folder = output_path === nothing ? settings.db_def_folder : output_path,
      django_prefix = django_prefix === missing ? settings.django_prefix : django_prefix,
    )
end

# The existing-file / mkpath guard, shared by both arities. `true` means "go ahead".
function _django_output_ready(model_output_path::String, model_path::String, force_replace::Bool)::Bool
  if isfile(model_output_path) && !force_replace
      @warn(
          "The file '$(model_output_path)' already exists, use force_replace=true to replace it"
      )
      return false
  elseif !ispath(model_path)
      mkpath(model_path)
  end
  return true
end

# A `models.py` given as a PATH is read; given as source text it is used as is. The newline test is
# what tells them apart — a path never contains one.
function _django_source_text(model_py_string::String)::String
  if !occursin('\n', model_py_string) && isfile(model_py_string)
    return django_to_string(model_py_string)
  end
  return model_py_string
end

"""
  import_models_from_django(model_py_string::String; db::String = DB_PATH, force_replace::Bool = false, file::String = "automatic_models.jl", output_path::Union{Nothing, String} = nothing, django_prefix::Union{Nothing, String, Missing} = missing, auth_user_model::Union{Nothing, String} = nothing, strict_relations::Bool = false, strict_fields::Bool = false, binding_overrides::AbstractDict = Dict{String, String}(), autofields_ignore::Vector{String} = ["Manager"], parameters_ignore::Vector{String} = ["help_text"])

Imports Django models from a given `model.py` file content string and generates corresponding Julia models.

For a project whose models are split across several Django apps, pass `"<app_label>" => "<path>"`
pairs instead — see the [`Vector{Pair}` method](@ref import_models_from_django(::AbstractVector{<:Pair})).

# Arguments
- `model_py_string::String`: The content of the `model.py` file as a string; user django_to_string(path) to read the file; or insert the file path.
- `db::String`: The configuration key used to resolve settings (usually the db folder path). The generated file is written to that configuration's `db_def_folder` unless `output_path` overrides it, and the table-name prefix comes from that configuration's `django_prefix` unless `django_prefix` overrides it. Defaults to `DB_PATH`.
- `force_replace::Bool`: If `true`, forces replacement of the existing models file. Defaults to `false`.
- `file::String`: The name of the file to save the generated models. Defaults to `"automatic_models.jl"`.
  Its name without `.jl` becomes the module's name, so it must be a Julia identifier
  (`f1_models.jl`, not `f1-models.jl`) and not a name the file imports (`Models`, `CASCADE`, …);
  otherwise the call raises `ModelDefinitionError` and writes no models file (#1486).
- `output_path::Union{Nothing, String}`: Directory to write the generated file into, overriding the resolved config's `db_def_folder`. Use this to stage a *foreign* Django app's models next to their copied `model.py` (e.g. `"db_garage"`) while still resolving `db` for its Settings. Defaults to `nothing` (use `db_def_folder`).
- `django_prefix::Union{Nothing, String, Missing}`: The Django **app label** whose tables are being imported — in practice, the prefix Django puts on them. `missing` inherits the resolved config's `django_prefix`; `nothing` emits unprefixed table names; a `String` (e.g. `"garage"`) forces `<prefix>_<table>`. Use this when the imported app uses a different Django `app_label` than the `db` config's. Defaults to `missing` (inherit).

  Since #345 the prefix is written into **`db_table`**, not into the positional model name:
  `class Pit_board` under `django_prefix = "garage"` emits
  `Pit_board = Models.Model(db_table = "garage_pit_board", …)` — the logical name `"pit_board"` is the
  binding lowercased, so it is left for loading to derive (#1043). A `Meta.db_table` in the
  Django source still overrides it, exactly as in Django. An empty string is treated as no prefix.

  Each auto-derived `ManyToManyField` also gets its join table pinned to Django's spelling, which is
  `<the owning model's table>_<field>` — so `garage_pit_board_lanes` normally, but
  `<Meta.db_table>_<field>` when the class declares one. PormG's own derivation
  (`<logical model>_<field>`) reproduces neither. A field carrying its own `db_table`, or a
  `through=`, is left alone.
- `auth_user_model::Union{Nothing, String}`: which model `settings.AUTH_USER_MODEL` refers to, spelled as Django spells it (`"access.User"`, or a bare `"User"` when unambiguous). Defaults to `nothing`, which auto-detects the single class inheriting `AbstractUser`. If a relation names `settings.AUTH_USER_MODEL` and there is not exactly one candidate, the import raises `InvalidMigrationError` naming them — deliberately hard, since one omitted keyword would otherwise turn every user relation in the project into a plain integer column.
- `strict_relations::Bool`: when `false` (the default), a relation whose target is not in this import keeps its column and loses only the relation metadata, with a `# PormG:` marker saying so. `true` raises `InvalidMigrationError` instead. The lenient default is what makes the importer usable on a project that touches `django.contrib`.
- `strict_fields::Bool`: when `false` (the default), a field whose Django type PormG does not implement (`FilePathField`, `SmallIntegerField`, …) is skipped — the column is not imported, and a `@warn` plus a `# PormG:` marker name the field, its class and its `models.py` line. `true` raises `InvalidMigrationError` instead. The lenient default exists because the alternative is not "one bad column": before it, a single unimplemented type aborted the import of every model in every app of the call. Note the skipped column still exists in the database, so `makemigrations` reads it as drift and proposes dropping it until you declare it by hand — which is the case `true` is for.
- `binding_overrides::AbstractDict`: `"<app_label>.<ClassName>" => "<JuliaBinding>"` (or a bare class name when unambiguous), to spell a generated binding differently from the derived one. The value must be a legal, capitalized Julia identifier that no other model claims; every violation is an error rather than a silent fallback.
- `autofields_ignore::Vector{String}`: Fields to ignore automatically. Defaults to `["Manager"]`.
- `parameters_ignore::Vector{String}`: Parameters to ignore during field processing. Defaults to `["help_text"]`.

# Description
This function checks if the specified models file already exists and creates it if necessary. It parses the provided `model.py` content string to extract Django model classes and their fields. For each class, it processes the fields, adds a primary key if none exists, and generates the corresponding Julia model code. The generated models are then saved to the specified file.

Relation targets are resolved to the Julia binding of the model they name (#346): `"self"`,
`"<app_label>.<ClassName>"` naming this file's own app, and `settings.AUTH_USER_MODEL` all work — all
three used to reach the generated file verbatim and throw at `set_models`.

`output_path` and `django_prefix` never mutate the shared `db` config: when either is set, a
throwaway render-only `Settings` (no database connection) drives the output directory and prefix.

# Example
import_models_from_django(django_to_string("/home/user/models.py"))

# Stage a foreign Django app (its models.py copied into db_garage/) with its own folder and prefix:
import_models_from_django("db_garage/models.py"; db="db", file="garage_models.jl",
                          output_path="db_garage", django_prefix="garage", force_replace=true)
"""
function import_models_from_django(
    model_py_string::String;
    db::String = DB_PATH,
    force_replace::Bool = false,
    file::String = "automatic_models.jl",
    output_path::Union{Nothing, String} = nothing,
    django_prefix::Union{Nothing, String, Missing} = missing,
    auth_user_model::Union{Nothing, String} = nothing,
    strict_relations::Bool = false,
    strict_fields::Bool = false,
    binding_overrides::AbstractDict = Dict{String, String}(),
    autofields_ignore::Vector{String} = ["Manager"],
    parameters_ignore::Vector{String} = ["help_text"]
  )

  render_settings = _django_render_settings(db, output_path, django_prefix)
  render_settings === nothing && return
  model_path = render_settings.db_def_folder
  _django_output_ready(joinpath(model_path, file), model_path, force_replace) || return

  # Recover and classify every module-level class (#340 parses them, #341 resolves their bases).
  # The parser itself is the validity test: the regex that used to guard this required the class
  # header to sit on ONE physical line, so once the parser learned to read a wrapped header it was
  # rejecting files it could handle.
  graph = _django_class_graph(_django_source_text(model_py_string))

  # check if model_py_string is a model.py file content and not a path
  if !any(c -> _is_emitted(graph.info[c.name]), graph.classes)
    @warn("The string does not contain a valid model.py content")
    return
  end

  # One app, whose label is the configured/overridden `django_prefix`. `_django_app_label` rather
  # than the raw field: an EMPTY prefix is the absence of one, spelled badly (#345), and treating it
  # as a label derives `_pit_lane` for a table called `pit_lane`.
  apps = [_DjangoApp(Models._django_app_label(render_settings), graph)]

  _import_django_apps(apps, render_settings;
                      file = file, model_path = model_path,
                      auth_user_model = auth_user_model,
                      strict_relations = strict_relations,
                      strict_fields = strict_fields,
                      binding_overrides = Dict{String, String}(String(k) => String(v) for (k, v) in binding_overrides),
                      autofields_ignore = autofields_ignore,
                      parameters_ignore = parameters_ignore)
end

"""
  import_models_from_django(apps::AbstractVector{<:Pair}; db::String = DB_PATH, force_replace::Bool = false, file::String = "automatic_models.jl", output_path::Union{Nothing, String} = nothing, auth_user_model::Union{Nothing, String} = nothing, strict_relations::Bool = false, strict_fields::Bool = false, binding_overrides::AbstractDict = Dict{String, String}(), autofields_ignore::Vector{String} = ["Manager"], parameters_ignore::Vector{String} = ["help_text"])

Import a **multi-app** Django project — `"<app_label>" => "<models.py path or source>"` pairs — into
one generated module.

```julia
import_models_from_django(
  ["core"    => "server/core/models.py",
   "access"  => "server/access/models.py",
   "imports" => "server/imports/models.py"];
  db = "f1_paddock", file = "models.jl", force_replace = true)
```

# Why one module and not one per app

A Django project with N apps is ONE database, and PormG is structurally one models file per
connection: `makemigrations`/`migrate` resolve a single `joinpath(db, settings.model_file)` and load
it into a single module. One module per app would not merely be unsupported — it would be invisible
to the migration engine. Emitting every app into one module also makes every cross-app foreign key a
same-module binding, which is the only thing `_resolve_target_model` can resolve.

Each model's physical table is `<app_label>_<lowercased class name>` (Django's own derivation), pinned
as `db_table`, so one file carries every app's tables. A `Meta.db_table` still overrides it.

# Class-name collisions

When two apps declare the same class name, **both** are renamed to `<app>_<class>` — binding
`Core_spectator` and `Access_spectator`, never `Spectator` and `Spectator2`. Renaming only the second would make
the output depend on the order the apps were listed, and `set_models` keys reverse accessors on the
logical name, so one model would answer to `spectator` and the other to `spectator2`. The rename is
lossless because `db_table` carries the real table either way. Use `binding_overrides` to choose a
different spelling.

# Arguments

Every keyword of the single-app method applies, except `django_prefix`: the app label now comes from
each pair. A `django_prefix` on the resolved config is **rejected**, not ignored — `get_model_name`
would strip that one prefix from *every* logical name, so `core_spectator` would become `spectator` while
`access_spectator` survived intact, and the reverse lookup would then want `Spectator` while the binding is
`Core_spectator`. Cheap to detect here; near-impossible to diagnose at query time.

# Relation targets

`"self"`, `"<app_label>.<ClassName>"`, a bare `"<ClassName>"` (same app first, then a globally unique
one), and `settings.AUTH_USER_MODEL` all resolve. A target outside the imported app set keeps its
column and loses the relation, with a `# PormG:` marker — see `strict_relations`.

See also [`import_models_from_django(::String)`](@ref), [`django_to_string`](@ref).
"""
function import_models_from_django(
    apps::AbstractVector{<:Pair};
    db::String = DB_PATH,
    force_replace::Bool = false,
    file::String = "automatic_models.jl",
    output_path::Union{Nothing, String} = nothing,
    auth_user_model::Union{Nothing, String} = nothing,
    strict_relations::Bool = false,
    strict_fields::Bool = false,
    binding_overrides::AbstractDict = Dict{String, String}(),
    autofields_ignore::Vector{String} = ["Manager"],
    parameters_ignore::Vector{String} = ["help_text"]
  )

  isempty(apps) && throw(InvalidMigrationError(
    "import: the app list is empty. Pass at least one \"<app_label>\" => \"<models.py>\" pair."))

  # `django_prefix = nothing` on the render Settings: the app label is per pair now, and a
  # connection-level prefix is refused below rather than silently combined with it.
  render_settings = _django_render_settings(db, output_path, nothing)
  render_settings === nothing && return

  configured = Models._django_app_label(Configuration.get_settings(db))
  configured === nothing || throw(InvalidMigrationError(
    "import: connection '$(db)' sets django_prefix = \"$(configured)\", which a multi-app import " *
    "cannot honor — the app label is per model here, and one connection-level prefix would be " *
    "stripped from EVERY logical name by get_model_name, leaving half the project's reverse " *
    "lookups pointing at names that do not exist. Remove django_prefix from that connection's " *
    "config; a single-app import that still needs it can pass django_prefix = \"$(configured)\" to " *
    "that call instead."))

  labels = Set{String}()
  staged = _AppScope[]
  for pair in apps
    label = strip(String(first(pair)))
    isempty(label) && throw(InvalidMigrationError(
      "import: an app label is empty. Every pair needs the Django app_label its tables are prefixed " *
      "with, e.g. \"core\" => \"server/core/models.py\"."))
    # The label is composed straight into a table name, so its shape is not cosmetic: `"My.app"`
    # yields `db_table = "My.app_spectator"`, and `_lookup_class_ref` splits `"<app>.<Class>"` on the
    # dot, so every qualified reference into such an app silently fails to resolve and degrades.
    # Django's own rule is that an app_label is a Python identifier.
    Base.isidentifier(label) || throw(InvalidMigrationError(
      "import: app label \"$(label)\" is not a valid Django app_label. A label is a Python " *
      "identifier — letters, digits and underscores, not starting with a digit — because Django " *
      "composes it into every table name and PormG splits \"<app_label>.<ClassName>\" on the dot."))
    lowercase(label) in labels && throw(InvalidMigrationError(
      "import: app label \"$(label)\" is listed more than once. Django app labels are unique within " *
      "a project, and two apps sharing one would collapse their tables onto the same names."))
    push!(labels, lowercase(label))
    source = String(last(pair))
    # A MISTYPED PATH is the silent-loss shape this arity invents, and it has to die here.
    # `_django_source_text` treats "no newline and not a file" as source text, so one wrong path out
    # of three parses to zero classes, contributes zero models, and turns every relation into that
    # app into a degraded column — three markers about missing models and not one line saying the
    # file does not exist. Source text always contains a newline, so the test has no false positive
    # worth the silence it would buy.
    if !occursin('\n', source) && !isfile(source)
      throw(InvalidMigrationError(
        "import: app \"$(label)\" points at \"$(source)\", which is not a file. A pair's value is " *
        "the path to that app's models.py, or its source text — and source text contains newlines, " *
        "so this is a path that does not exist."))
    end
    # The PATH is kept, not just its contents: it carries the app's package directory name, which is
    # the second key a Python module path may name this app by. Django's `AppConfig.label` is often
    # not the package directory (`server/core/models.py` imported as `from server.core.models import
    # …` while the label is `core`), so keeping both is what stops a legitimate import from reading
    # as third-party. Source text handed over inline has no path, and then the label is all there is.
    push!(staged, _app_scope(label, occursin('\n', source) ? nothing : source,
                             _py_logical_lines(_django_source_text(source))))
  end

  # Classification is deferred until every app is parsed, so each app's bases and enum references
  # resolve against the WHOLE project — its own classes first, then whatever this app's `models.py`
  # actually imports from the others. A shared abstract base in a `core` app is the shape that needs
  # it; see `_django_graph_from_scopes`.
  parsed = _DjangoApp[_DjangoApp(sc.label, _django_graph_from_scopes(staged, i))
                      for (i, sc) in enumerate(staged)]

  # An app that contributes no table is legal (a Django app can declare no models) but it is never
  # what you meant when the other apps reference it. It is reported per app by `_import_django_apps`,
  # beside its `# PormG:` marker, because whether its relations degrade depends on the class index
  # (an app of proxies resolves, #1181). Only the all-empty case is decided here.
  empty_apps = [app.label for app in parsed
                if !any(c -> _is_emitted(app.graph.info[c.name]), app.graph.classes)]

  if length(empty_apps) == length(parsed)
    @warn("None of the given files contains valid model.py content")
    return
  end

  model_path = render_settings.db_def_folder
  _django_output_ready(joinpath(model_path, file), model_path, force_replace) || return

  _import_django_apps(parsed, render_settings;
                      file = file, model_path = model_path,
                      auth_user_model = auth_user_model,
                      strict_relations = strict_relations,
                      strict_fields = strict_fields,
                      binding_overrides = Dict{String, String}(String(k) => String(v) for (k, v) in binding_overrides),
                      autofields_ignore = autofields_ignore,
                      parameters_ignore = parameters_ignore)
end

# The UniqueConstraints already stashed on a model by `_apply_unique_constraints!`. Applying
# constraints one at a time (so a rejection is per-constraint) means each call must carry the ones
# that already passed — the setter REPLACES the slot rather than appending to it.
_existing_unique_constraints(model::Models.ModelType)::Vector{Models.UniqueConstraint} =
  model.cache.unique_constraints

# The composite-index sibling of the above (#347). `_apply_indexes!` replaces its slot the same way,
# so applying one index at a time has to carry the ones that already passed.
_existing_indexes(model::Models.ModelType)::Vector{Models.Index} = model.cache.composite_indexes

# ── Class classification and inheritance (#341) ─────────────────────────────────────────────────
# Until #341 a class became a table iff its ENTIRE base list was one of two literals
# (`\((models\.Model|AbstractUser)\)`). That is a silent-loss shape, and the worst one in this file:
# `class SeasonTicket(TimeStampedModel):` matched neither literal, so the model was not imported and
# NOTHING said so — the same failure #340 exists to remove, one level up.
#
# Widening it to "any base list" is not safe either. A real models.py is full of QuerySet, Manager,
# ModelForm and serializer subclasses that are emphatically not tables, and importing those is the
# mirror-image defect. So the base list is RESOLVED against the file instead of string-matched, and
# the residual guess — a base this file does not define — is gated on whether the class actually
# declares columns.

# Bases that make a class a table root on their own.
const _MODEL_ROOT_BASES = ("models.Model", "Model", "db.models.Model", "django.db.models.Model")

# Roots that ALSO carry Django's auth columns (see `process_class_fields!`). `AbstractBaseUser` is
# deliberately absent: its field set is a strict subset of `AbstractUser`'s — no `username`,
# `email`, `is_staff`, `date_joined` — so treating the two as one root emits a user table missing
# real columns. It falls through to the unresolved path instead, which imports the model and states
# what is missing rather than inventing it.
const _AUTH_USER_BASES = ("AbstractUser", "models.AbstractUser", "auth_models.AbstractUser")

# Bases that are definitively NOT tables. Skipped in silence — a warning here is pure noise, and
# noise is what buried the one real finding in #340.
#
# Load-bearing, not belt-and-braces: the field gate below cannot replace this list, because a
# non-model class may still declare field-shaped members. `class PlainHelper(object)` with a
# `models.CharField(...)` in its body is exactly that case, and it is already a test.
const _NON_MODEL_BASES = (
  "object",
  "models.TextChoices", "models.IntegerChoices", "models.Choices",
  "TextChoices", "IntegerChoices", "Choices",
  "models.Manager", "models.QuerySet", "Manager", "QuerySet",
  "Enum", "IntEnum", "StrEnum", "ABC", "Exception",
)

"""
    _ClassInfo

What the importer decided about one `class` in the source.

`kind` is one of:

- `:concrete` — becomes a table.
- `:abstract` — `Meta.abstract = True`: a base only. Emits nothing; its fields merge into children.
- `:mti` — Django *multi-table inheritance*, i.e. a base that itself becomes a table. Refused, and
  deliberately so: Django gives the child its own table keyed by a `<parent>_ptr_id` one-to-one to
  the parent, which PormG cannot express. Emitting the child with merged fields would duplicate the
  parent's columns; emitting it without them would lack the primary key Django actually created.
  Both put a schema on disk that does not match the database, so neither is emitted.
- `:not_a_model` — a QuerySet, Manager, Form, enum or plain helper. Skipped silently.

`unresolved` holds bases that name nothing this module can see (`from core.models import
TimeStampedModel` without that app in the run, or a base from a third-party library). The class is
still imported — dropping it would re-create the vanishing-model bug — but it carries a marker
saying whose fields are missing. Importing several apps together (#346) resolves these, provided
this module actually imports the name (#370).

`ancestry_lost` marks the ONE `:not_a_model` that is not a helper: a class whose entire base list is
unresolvable and which declares no column of its own, so nothing distinguishes it from a plain
`class Foo(SomeMixin)`. It is recorded at the point the decision is made rather than recomputed by
the reporter, because rederiving it there means two predicates that have to agree — and the reporter
would have to guess whether `:not_a_model` came from a blacklisted base, a `Meta.model`, or this.

`mti_parent` is the concrete base AS WRITTEN — `"Driver"`, `"RacingDriver"`, `"racing_models.Driver"`
— which is what a marker quotes. `mti_parent_ref` is the class it resolved to, as `(scope index,
class name)`, which is what anything that has to FIND the parent reads (#1180). Matching the written
token as a Django reference worked only for a bare name: an import alias or a dotted base named
nothing, so a proxy written that way never resolved and every relation to it degraded.
"""
struct _ClassInfo
  kind::Symbol
  bases::Vector{String}
  parents::Vector{String}              # in-file ABSTRACT bases whose fields this class inherits
  unresolved::Vector{String}           # bases nothing in scope defines
  mti_parent::Union{String, Nothing}
  mti_parent_ref::Union{Tuple{Int, String}, Nothing}
  meta::Dict{String, String}
  is_auth_user::Bool
  proxy::Bool
  ancestry_lost::Bool
end

# A class this importer emits a `Models.Model(...)` for. A proxy is `:concrete` in every other
# respect but shares its parent's table, so emitting it would declare that table twice.
_is_emitted(ci::_ClassInfo)::Bool = ci.kind === :concrete && !ci.proxy

"""
    _class_bases(cls) -> Vector{String}

The base list of a class header, split on its top-level commas. A token carrying a top-level `=`
(`class Foo(Base, metaclass=abc.ABCMeta)`) is a class keyword, not a base, and is dropped.
"""
function _class_bases(cls::PyClass)::Vector{String}
  out = String[]
  isempty(strip(cls.bases)) && return out
  for t in split_field_options(cls.bases)
    tt = strip(t)
    isempty(tt) && continue
    _split_top_level_assign(tt) === nothing || continue
    push!(out, String(tt))
  end
  return out
end

# Namespaces a *database* field can be called through. `""` is the bare form
# (`from django.db.models import CharField` → `caption = CharField(...)`), which is ordinary Django
# and also how third-party fields arrive (`ArrayField`, django-mptt's `TreeForeignKey`).
const _MODEL_FIELD_NAMESPACES = ("", "models", "db.models", "django.db.models")

# The dotted prefix of a call's target: `forms.CharField(` → "forms", `CharField(` → "", and
# `a.b.Thing(` → "a.b". `nothing` when `rhs` is not a call at all.
const _CALL_NAMESPACE_RE = r"^((?:[A-Za-z_]\w*\s*\.\s*)*)([A-Za-z_]\w*)\s*\("

function _field_call_namespace(rhs::AbstractString)::Union{String, Nothing}
  m = match(_CALL_NAMESPACE_RE, rhs)
  m === nothing && return nothing
  return String(strip(replace(rstrip(strip(m.captures[1]), '.'), r"\s+" => "")))
end

# True when the class's OWN body declares at least one DATABASE column. This is the gate that lets an
# unrecognised base list be treated as a model without a blacklist that has to be exhaustive.
#
# `models.X(...)` is not the only spelling — `from django.db.models import CharField` then
# `caption = CharField(...)` is ordinary Django, and #340 already added `_looks_like_a_field_call` to
# recognise it. Matching only the dotted form made the gate and that reporter disagree, and the gate
# won: such a model was dropped in silence.
#
# But accepting *any* field-shaped call is the mirror defect, and a worse one — it puts junk in the
# schema instead of leaving it out. A plain `forms.Form` and a DRF `serializers.Serializer` have no
# `Meta.model` to exclude them and their members are `forms.CharField(...)` /
# `serializers.CharField(...)`, which `_looks_like_a_field_call` accepts because `_CALL_TARGET_RE`
# discards the namespace and tests only the suffix. Both imported as `id`-only tables that reach
# `makemigrations` as real `CREATE TABLE`s.
#
# So the namespace is the discriminator, and it is the one piece of information already in the
# source: `models.CharField` and `forms.CharField` differ by nothing else.
function _declares_fields(cls::PyClass)::Bool
  for s in cls.body
    p = _match_field_statement(s.text)
    p === nothing && continue
    # `models.X(...)`, matched by _FIELD_CALL_RE — or an `ArrayField` through any namespace (#943):
    # Django's FORM counterparts are `SimpleArrayField`/`SplitArrayField`, so a target named exactly
    # `ArrayField` is the model field and needs no namespace discriminator.
    p.type === nothing || return true
    _looks_like_a_field_call(p.args) || continue
    ns = _field_call_namespace(p.args)
    if ns !== nothing && ns in _MODEL_FIELD_NAMESPACES
      return true
    end
  end
  return false
end

# `abstract = True` / `proxy = True`, read off the raw right-hand side.
_meta_is_true(raw::AbstractString)::Bool = parse_value(raw) === true

"""
    _AppScope

One app's contribution to an import run: its `label`, the `keys` a Python module path may name it
by, its own `classes` in source order, the `own` name→class table (first-wins), its
[`_PyImports`](@ref), and `consts` — every simple assignment in the module and in each root class
body, read by [`_resolve_py_constant`](@ref) (#948).

`keys` is EMPTY for the single-app arity. That is not a detail — it is what makes the one-app path
provably unchanged by #370: with no key, no module path can ever match an app, so import and star
resolution cannot fire and `_resolve_base` degenerates to a lookup in `own`, exactly the
`haskey(index, b)` the flat index used to perform.
"""
struct _AppScope
  label::String
  keys::Vector{String}
  pkg_path::Vector{String}             # lowercased package chain of this app's models.py; see below
  classes::Vector{PyClass}
  own::Dict{String, PyClass}
  imports::_PyImports
  consts::Dict{String, Dict{String, Vector{Tuple{Int, String}}}}
end

# The package chain leading to this app's models module: `server/core/models.py` and
# `server/core/models/__init__.py` both give `["server", "core"]`. Empty when the app was handed over
# as source text, which has no location to compare against.
#
# Absolute leading components (a temp dir, a checkout root) are harmless because the only thing that
# ever reads this is a SUFFIX comparison — how a Python import spells the path depends on where
# `sys.path` is rooted, and only the tail is knowable.
function _app_pkg_path(path::Union{Nothing, AbstractString})::Vector{String}
  path === nothing && return String[]
  d = dirname(String(path))
  lowercase(basename(d)) == "models" && (d = dirname(d))
  comps = [lowercase(c) for c in split(replace(d, '\\' => '/'), '/') if !isempty(c)]
  return comps
end

# Django's `AppConfig.label` is frequently not the package directory name, so the directory is
# carried as a SECOND key rather than as a replacement: whichever of the two an import spells, it
# resolves.
_app_package_key(path::Union{Nothing, AbstractString})::Union{Nothing, String} =
  (p = _app_pkg_path(path); isempty(p) ? nothing : p[end])

function _app_scope(label::AbstractString, path::Union{Nothing, AbstractString},
                    stmts::Vector{PyStmt})::_AppScope
  classes = _py_classes(stmts)
  own = Dict{String, PyClass}()
  for c in classes
    haskey(own, c.name) || (own[c.name] = c)   # first-wins; a module-level redefinition is pathological
  end
  keys = String[]
  pkg = String[]
  if !isempty(label)
    push!(keys, lowercase(label))
    pkg = _app_pkg_path(path)
    d = isempty(pkg) ? nothing : pkg[end]
    (d === nothing || d in keys) || push!(keys, d)
  end
  consts = Dict{String, Dict{String, Vector{Tuple{Int, String}}}}("" => _py_const_bindings(stmts, 0))
  for (name, c) in own
    consts[name] = _py_const_bindings(c.body, nothing)
  end
  return _AppScope(String(label), keys, pkg, classes, own, _py_imports(stmts), consts)
end

"""
    _app_for_module(scopes, mod) -> Union{Int, Nothing}

The app in `scopes` that a Python module path names, or `nothing`.

A component `c` names an app when `c` is one of that app's keys (its label or its package directory)
**and** the app's models module follows — `core.models`, `core.models.base` — or nothing follows,
which is the app package re-exporting through its `__init__.py` (`from core import …`). Components
are scanned RIGHT TO LEFT, because a nested app package is ordinary and a left-to-right first match
would stop at `apps`/`server` and resolve nothing.

**Anything in front of the key must be where the app actually lives.** That is the load-bearing
half, and matching the key plus a `models` tail alone is not enough: `from wagtail.core.models
import Page` — the canonical Wagtail import — has a key `core` followed by `models`, so a project
with a `core` app read a third-party base as its own and refused the child as multi-table
inheritance. #370 verbatim, one module name over. So `comps[1:i]` must be a SUFFIX of the app's
`pkg_path`; `apps.core.models` resolves for an app at `apps/core/`, and `wagtail.core.models` for
the same app does not. A key at position 1 needs no prefix to agree with, which is what keeps the
plain `core.models` spelling working — and what makes an app handed over as SOURCE TEXT (no path,
so no `pkg_path`) reachable only by that plain spelling.

`from core.forms import SeasonTicket` is refused by the same rule: a sibling module is not the models
module, and binding a form to a model would be the same defect one file over.

The prefix check is deliberately NOT total: position 1 has nothing in front of it, so a *top-level*
distribution whose package name equals an app key (`from core.models import X` where `core` is a
third-party package) still resolves. Closing that would take the plain `<label>.models` spelling
with it, and that is the spelling an app handed over as source text can only be reached by.

`pkg_path` is read from the path the CALLER passed, not from an importable root, so how deeply the
path is spelled decides which qualified spellings match: an app passed as `"core/models.py"` cannot
match `apps.core.models` even when Python roots it there. It degrades to an unresolved base with a
marker, never to a wrong match.

**A SINGLE leading dot names this app's own package and can never name another app.** `from .base
import X` is `base.py` next to this `models.py`, and `from .core.models import X` is an internal
`core/` subpackage — both leave components that are perfectly ordinary app labels once the dot is
stripped, and reading them as another app is #370 again. **Two or more dots ascend** to a parent
package, which is exactly how a project laid out as `apps/{core,shop}/` writes a genuine cross-app
import (`from ..core.models import TimeStampedModel`), so those do resolve.
"""
function _app_for_module(scopes::Vector{_AppScope}, mod::AbstractString)::Union{Int, Nothing}
  dots = something(findfirst(!isequal('.'), mod), lastindex(mod) + 1) - 1
  dots == 1 && return nothing                          # this app's own package — never another app
  comps = [lowercase(c) for c in split(mod, '.') if !isempty(c)]
  isempty(comps) && return nothing
  for i in length(comps):-1:1
    # Either the app's models module follows the key, or nothing does (the package re-export).
    (get(comps, i + 1, "") == "models" || i == length(comps)) || continue
    key = comps[i]
    for (j, sc) in enumerate(scopes)
      key in sc.keys || continue
      # Position 1 has nothing in front of it to disagree with. Anything deeper must match where the
      # app's models.py actually sits, or a vendor package sharing the app's name resolves into it.
      (i == 1 || (length(sc.pkg_path) >= i && sc.pkg_path[end - i + 1:end] == comps[1:i])) || continue
      return j
    end
  end
  return nothing
end

"""
    _resolve_base(scopes, from_idx, token) -> Union{Tuple{Int, PyClass}, Nothing}

The class a base token names, as seen from app `from_idx`, with the app that owns it.

The app's OWN classes win — Django's rule for an unqualified reference, and the precedence #346
documents. Everything else has to be imported: a name this `models.py` never bound is not in scope
in Python, so resolving it against another app would invent an inheritance edge the project does not
have (#370).

A dotted token (`racing_models.Driver`, `racing.models.Driver`) names a class through a MODULE and
goes to [`_resolve_dotted`](@ref) (#1197).
"""
function _resolve_base(scopes::Vector{_AppScope}, from_idx::Int, token::AbstractString)
  haskey(scopes[from_idx].own, token) && return (from_idx, scopes[from_idx].own[token])
  occursin('.', token) && return _resolve_dotted(scopes, from_idx, token)
  return _resolve_imported(scopes, from_idx, String(token), Set{Tuple{Int, String}}())
end

"""
    _resolve_dotted(scopes, from_idx, token) -> Union{Tuple{Int, PyClass}, Nothing}

The class a base written as `<module>.<Class>` names, as seen from app `from_idx` (#1197). Django and
Python treat `class Pilot(racing_models.Driver)` after `from racing import models as racing_models`,
and `class Pilot(racing.models.Driver)` after `import racing.models`, as the same class as
`class Pilot(Driver)` after `from racing.models import Driver`. Resolving only the last spelling
dropped a proxy's relations, merged no fields from a dotted abstract base, and imported a dotted
concrete base's child as a table of its own.

The prefix must be a module this `models.py` bound: through a plain `import` (`_PyImports.modules`),
or through `from <package> import <module>` (`names`, whose origin is then the module). The module
must then be an imported app's models module, by the same rule a `from` import follows
(`_app_for_module`), so `forms.Form` and `serializers.Serializer` stay unresolved and are still read
as helpers. A `from` import binds a module only when what it imports is `models`; any other prefix is
a class (`Driver.Inner`, a nested class, never a model) or a name nothing here defines, and resolves
to nothing.
"""
function _resolve_dotted(scopes::Vector{_AppScope}, from_idx::Int,
                         token::AbstractString)::Union{Tuple{Int, PyClass}, Nothing}
  t = replace(String(token), r"\s*\.\s*" => ".")
  k = findlast('.', t)
  prefix, cls = t[1:prevind(t, k)], t[nextind(t, k):end]
  (isempty(prefix) || isempty(cls)) && return nothing
  imp = scopes[from_idx].imports
  mod = get(imp.modules, prefix, nothing)
  if mod === nothing
    occursin('.', prefix) && return nothing
    entry = get(imp.names, prefix, nothing)
    entry === nothing && return nothing
    (from_mod, origin) = entry
    # Only `from <package> import models [as x]` binds a models MODULE. Any other origin is a class
    # or a name the import cannot see (`from racing.models import Driver` then `Driver.Inner`), and
    # appending it to the path would let `_app_for_module` match the `racing.models` in front of it.
    origin == "models" || return nothing
    mod = endswith(from_mod, ".") ? string(from_mod, origin) : string(from_mod, ".", origin)
  end
  a = _app_for_module(scopes, mod)
  a === nothing && return nothing
  haskey(scopes[a].own, cls) && return (a, scopes[a].own[cls])
  # A re-export façade: the models module imported the class from another app.
  return _resolve_imported(scopes, a, String(cls), Set{Tuple{Int, String}}())
end

# `seen` is keyed by (app, NAME), not by app. The token changes across a re-export hop — an app
# reached for `Foo` may still have to be asked about `Bar` — so an app-keyed set makes a second,
# valid branch of the star-import loop below return `nothing` purely because an earlier branch had
# already visited that app for a different name. That made the result depend on the ORDER of two
# `from … import *` lines.
function _resolve_imported(scopes::Vector{_AppScope}, idx::Int, token::String,
                           seen::Set{Tuple{Int, String}})::Union{Tuple{Int, PyClass}, Nothing}
  (idx, token) in seen && return nothing
  push!(seen, (idx, token))
  imp = scopes[idx].imports
  entry = get(imp.names, token, nothing)
  if entry !== nothing
    (mod, origin) = entry
    a = _app_for_module(scopes, mod)
    # The name is BOUND, and bound to something outside the app set — a third-party base. Stopping
    # here rather than falling through to the star imports is the #370 fix itself.
    a === nothing && return nothing
    haskey(scopes[a].own, origin) && return (a, scopes[a].own[origin])
    # A re-export façade: `reports` imports from `access`, which imported it from `core`. Common
    # enough in projects with a "base app" that not following it would be a fresh silent loss.
    return _resolve_imported(scopes, a, origin, seen)
  end
  for mod in imp.stars
    a = _app_for_module(scopes, mod)
    a === nothing && continue
    haskey(scopes[a].own, token) && return (a, scopes[a].own[token])
    r = _resolve_imported(scopes, a, token, seen)
    r === nothing || return r
  end
  return nothing
end

# ── Custom field classes (#1041) ─────────────────────────────────────────────────────────────────
# `class BatchField(models.CharField)` with `batch_no = BatchField(max_length=50)` used to take the
# "field-shaped call the importer cannot read" path: the column was dropped, and the marker said the
# next `makemigrations` would propose DROPPING it. The base type is in the source, so it is read.

# Methods that make the column something other than the base's. Any of them on a class in the chain
# refuses the import: the base type is then provably not the column type, and declaring it anyway
# hands `makemigrations` a wrong ALTER. `contribute_to_class` is here because it can add columns
# (django-money's currency column is the classic case).
const _FIELD_SCHEMA_HOOKS = ("db_type", "db_parameters", "get_internal_type", "rel_db_type",
                             "contribute_to_class")

# Modules a bare base may be imported from and still name a Django model field.
const _DJANGO_FIELD_MODULES = ("django.db.models", "django.db.models.fields",
                               "django.db.models.fields.related", "django.db.models.fields.json")

# `models.CharField`, `db.models.CharField`, `django.db.models.CharField` — the namespaces
# `_MODEL_FIELD_NAMESPACES` accepts, minus the bare form, which needs its import checked instead.
const _DOTTED_MODEL_FIELD_RE = r"^(?:django\s*\.\s*db\s*\.\s*models|db\s*\.\s*models|models)\s*\.\s*(\w+)$"

# The Django model-field type a base token names in app `app`'s module, or `nothing` when it names
# none. A bare name counts only when that module imported it from Django: `CharField` bound by
# `from mylib import CharField` is somebody else's class.
function _django_field_base(scopes::Vector{_AppScope}, app::Int, token::AbstractString)
  m = match(_DOTTED_MODEL_FIELD_RE, token)
  m === nothing || return String(m.captures[1])
  entry = get(scopes[app].imports.names, String(token), nothing)
  entry !== nothing && entry[1] in _DJANGO_FIELD_MODULES && return entry[2]
  return nothing
end

# A column type is knowable from the name alone only for a concrete field. `models.Field` (and the
# equally abstract `RelatedField`) has no column type of its own — a direct subclass says what it stores through `db_type`, which the
# importer cannot evaluate.
const _ABSTRACT_DJANGO_FIELDS = ("Field", "RelatedField")
_is_concrete_field_name(x::AbstractString) =
  !(x in _ABSTRACT_DJANGO_FIELDS) && any(sfx -> endswith(x, sfx), _FIELD_NAME_SUFFIXES)

# True when `token`, in app `app`'s module, names a Django field class — concrete or `Field` itself.
function _is_field_class_base(scopes::Vector{_AppScope}, app::Int, token::AbstractString)::Bool
  x = _django_field_base(scopes, app, token)
  return x !== nothing && (x in _ABSTRACT_DJANGO_FIELDS || _is_concrete_field_name(x))
end

"""
    _resolve_field_subclass(scopes, app, token) -> Union{Nothing, NamedTuple}

Resolve a custom field class `token`, called from app `app`, to the Django model-field type it
subclasses (#1041). The chain is walked transitively, and across apps through the import table:
`class A(models.CharField)` then `class B(A)` gives `CharField` for both.

`nothing` when no Django field type is reachable — the call target is not a class in scope, or every
base is third-party or another module the import does not cover. The caller keeps its "cannot read"
marker unchanged for those.

Otherwise `(base, written, chain, init_override, refusal)`:

- `base` — the Django type (`"CharField"`), and `written` the base token as the source spelled it;
- `chain` — the classes walked, the call target first, ending at the one that names `base`;
- `init_override` — some class in the chain defines `__init__`, which may fill in options
  (`kwargs.setdefault("max_length", 50)`) that the call site does not show;
- `refusal` — `nothing`, or why the base type cannot stand for the column: a class in the chain
  overrides one of `_FIELD_SCHEMA_HOOKS`, or inherits a base the importer cannot see and which could
  do the same.
"""
function _resolve_field_subclass(scopes::Vector{_AppScope}, app::Int, token::AbstractString)
  found = Ref{Any}(nothing)        # (chain, base, written) of the first Django field base reached
  init_override = Ref(false)
  hooks = Tuple{String, String}[]  # (class, method)
  unseen = Tuple{String, String}[]  # (class, base it names that nothing in scope defines)
  seen = Set{Tuple{Int, String}}()

  function walk(a::Int, tok::AbstractString, path::Vector{String})
    r = _resolve_base(scopes, a, tok)
    r === nothing && return false
    (ba, cls) = r
    (ba, cls.name) in seen && return true      # a diamond or a cycle: already walked
    push!(seen, (ba, cls.name))
    here = vcat(path, cls.name)
    "__init__" in cls.methods && (init_override[] = true)
    for meth in cls.methods
      meth in _FIELD_SCHEMA_HOOKS && push!(hooks, (cls.name, meth))
    end
    for b in _class_bases(cls)
      b == "object" && continue
      x = _django_field_base(scopes, ba, b)
      if x !== nothing
        # Django's own non-concrete bases (`models.Field`, a mixin from `django.db.models`) add no
        # column of their own and override nothing a concrete field defines, so they are neither the
        # base nor a reason to refuse.
        _is_concrete_field_name(x) && found[] === nothing && (found[] = (here, x, b))
        continue
      end
      # Every base is walked, a mixin too: Python's MRO puts a mixin's `db_type` ahead of the
      # field's, so a hook anywhere in the hierarchy decides the column.
      walk(ba, b, here) || push!(unseen, (cls.name, b))
    end
    return true
  end

  walk(app, token, String[]) || return nothing
  found[] === nothing && return nothing
  (chain, base, written) = found[]

  refusal = if !isempty(hooks)
    (c, meth) = first(hooks)
    "'$(c)' overrides $(meth)(), so its column is not necessarily a $(base)"
  elseif !isempty(unseen)
    join(("'$(c)' inherits '$(b)'" for (c, b) in unique(unseen)), ", ") *
      ", which the importer cannot see — it may override the column type"
  else
    nothing
  end
  return (base = String(base), written = String(written), chain = chain,
          init_override = init_override[], refusal = refusal)
end

# Emit one "imported as <base>" note (#1041): the `@warn` and the `# PormG:` marker, together, as
# every annotated row of the import contract does. `n` is `(marker, field, class, line, base)`.
function _emit_subclass_note!(markers::Vector{String}, class_label::AbstractString, n)
  (note, fname, ctype, line, base) = n
  @warn "import: custom field class imported as its Django base type; its Python-side behaviour is not replicated" field=fname class=class_label line=line custom_type=ctype base=base
  push!(markers, note)
  return markers
end

"""
    _ClassifyState

The working tables of one classification run, all keyed by `(app index, class name)`.

Keying by app is not bookkeeping. A bare class name is ambiguous the moment two apps declare one —
which `_build_class_index`'s whole collision machinery exists because they DO — and both tables here
are consulted across app boundaries as the walk follows a base into the app that defines it.
`visiting` in particular reported a false inheritance cycle: `core.Bar(Foo)` reached from `L.Foo`
found `"Foo"` already in a bare-name set, refused `core.Bar`, poisoned `L.Foo`, and dropped the
model in silence.

`resolved` records the edge each `(app, token)` pair took, so the projection that builds the public
graph can follow exactly the chain classification followed.
"""
struct _ClassifyState
  scopes::Vector{_AppScope}
  info::Dict{Tuple{Int, String}, _ClassInfo}
  visiting::Set{Tuple{Int, String}}
  resolved::Dict{Tuple{Int, String}, Tuple{Int, PyClass}}
end

_ClassifyState(scopes::Vector{_AppScope}) =
  _ClassifyState(scopes, Dict{Tuple{Int, String}, _ClassInfo}(), Set{Tuple{Int, String}}(),
                 Dict{Tuple{Int, String}, Tuple{Int, PyClass}}())

function _classify_class!(st::_ClassifyState, app::Int, cls::PyClass)::_ClassInfo
  key = (app, cls.name)
  haskey(st.info, key) && return st.info[key]

  meta = _parse_meta_options(cls.meta)
  bases = _class_bases(cls)
  abstract = _meta_is_true(get(meta, "abstract", ""))
  proxy = _meta_is_true(get(meta, "proxy", ""))
  is_auth = any(b -> b in _AUTH_USER_BASES, bases)

  # An inheritance CYCLE is malformed Python. Refuse the class rather than recurse forever; not
  # memoized, because the in-progress outer call owns the entry for this name.
  if key in st.visiting
    return _ClassInfo(:not_a_model, bases, String[], String[], nothing, nothing, meta, is_auth, proxy,
                      false)
  end

  is_root = is_auth || any(b -> b in _MODEL_ROOT_BASES, bases)
  # `Meta.model = X` is the definitive signature of a class that DESCRIBES a model rather than being
  # one — ModelForm, ModelSerializer, FilterSet. Django's own `ModelBase` rejects the attribute
  # ("class Meta got invalid attribute(s): model"), so a real model can never carry it. This is an
  # absolute exclusion, unlike the base-list blacklist below.
  describes_a_model = haskey(meta, "model")
  # Only consulted once nothing better is known — see the `kind` selection, where a model root, an
  # abstract parent and a concrete parent all outrank it. Filtering out bases this file defines
  # would be redundant here for exactly that reason; the in-file lookup that matters happens in the
  # resolution loop below.
  non_model = any(b -> b in _NON_MODEL_BASES, bases)

  parents = String[]
  unresolved = String[]
  mti_parent::Union{String, Nothing} = nothing
  mti_parent_ref::Union{Tuple{Int, String}, Nothing} = nothing
  poisoned = false

  # Bases are resolved even when one of them is blacklisted, because a blacklisted base no longer
  # decides the outcome on its own — see the `kind` selection below.
  #
  # A RESOLVED base is tested BEFORE `_NON_MODEL_BASES`, and that ordering is the whole fix for a
  # real silent loss: `Manager`, `Choices` and `Enum` are perfectly good model names — a Manager in
  # an HR schema is a person — and dismissing such a base by NAME made the class invisible as an
  # ancestor. Its children then resolved no parent, fell through to `non_model`, and were dropped
  # without a word, taking the base's columns with them. A definition always outranks a name on a
  # list — and now that resolution is import-aware, it is only the definition this module can
  # actually SEE, so `class Foo(Manager)` in an app that wrote `from django.db.models import
  # Manager` correctly falls to the blacklist instead of borrowing another app's `Manager` class.
  push!(st.visiting, key)
  try
    for b in bases
      (b in _MODEL_ROOT_BASES || b in _AUTH_USER_BASES) && continue
      r = _resolve_base(st.scopes, app, b)
      if r !== nothing
        (bapp, bcls) = r
        st.resolved[(app, b)] = r
        # Recursion carries the RESOLVED app, never the importing one. A base's own bases are names
        # in ITS module, so classifying `core.Audited` in the importing app's namespace loses
        # `TimeStampedModel`, makes `Audited` field-less and therefore `:not_a_model`, poisons the
        # child — and the child is then dropped with no marker at all, which is strictly worse than
        # the defect this change exists to remove.
        pk = _classify_class!(st, bapp, bcls).kind
        if pk === :abstract
          push!(parents, b)
        elseif pk === :concrete || pk === :mti
          # Inheriting anything that becomes a table IS multi-table inheritance. A `:mti` parent
          # is already refused above us, and refusing here too keeps the chain from emitting a
          # child whose parent never existed.
          if mti_parent === nothing
            mti_parent = b
            mti_parent_ref = (bapp, bcls.name)
          end
        else  # :not_a_model — a Manager/QuerySet/helper base makes this one a helper too
          poisoned = true
        end
      elseif b in _NON_MODEL_BASES
        # A known non-model NAME that nothing in scope defines. Already reflected in `non_model`;
        # it is not an unresolved ancestor, so it must not be marked as one.
        continue
      else
        push!(unresolved, b)
      end
    end
  finally
    delete!(st.visiting, key)
  end

  kind = if describes_a_model || isempty(bases)
    :not_a_model
  elseif proxy
    # A proxy subclasses a CONCRETE model, which is otherwise the multi-table-inheritance shape —
    # but `proxy = True` is Django saying "no new table", not "a second table keyed to the parent".
    # Classified as a model so the caller reports it as a proxy; `_is_emitted` still refuses it.
    :concrete
  elseif mti_parent !== nothing
    :mti
  elseif is_root || !isempty(parents)
    # A recognised model root WINS over EVERY non-model base — both the blacklist (`non_model`) and
    # an in-file helper (`poisoned`). `class CrewBase(models.Model, ExportMixin)` is ordinary
    # Django, and so is `class Absence(models.Model, object)`, which is the only legal ordering
    # since `object` must come last. Testing either flag first dropped the whole model in SILENCE —
    # the shape this issue exists to close.
    #
    # Such a base contributes no columns either way: Django collects fields only from bases that
    # carry `_meta`, so a plain mixin's attributes are inherited as Python, never as schema.
    abstract ? :abstract : :concrete
  elseif non_model || poisoned
    # No model root and no abstract parent, and a base that is definitively not a model — a
    # `class PlainHelper(object)` or `class Foo(SomeQuerySet)`. A helper deriving from a helper.
    :not_a_model
  elseif !isempty(unresolved) && _declares_fields(cls)
    # Nothing in the base list is recognisable, but the body declares real columns — so this is a
    # model whose ancestry we cannot see, not a helper. Import it; the caller marks what is missing.
    abstract ? :abstract : :concrete
  else
    :not_a_model
  end

  # Reached the final `else` with bases nothing could resolve: every column this class has lives in a
  # base the importer cannot see, so there is no evidence either way and it is skipped. Recorded so
  # the reporter can say so — skipping it in silence is how a real model disappears without a trace.
  #
  # Restricted to BARE base names, using the same discriminator `_declares_fields` uses one screen
  # down: a namespace is the one piece of information already in the source. `forms.Form` and
  # `serializers.Serializer` are dotted, so they name a module, and a dotted token still UNRESOLVED
  # here names one outside the import (one inside it resolved, #1197) — those are helpers,
  # definitively, and marking them would be pure noise on every `models.py` that also holds a
  # ModelForm. A BARE `TeamPrincipal` is the ambiguous one:
  # it is exactly what an `import` would have bound, which is what makes it worth a line.
  #
  # Deliberately NOT narrowed further by "the name was imported from a module naming no app". That
  # test cannot tell a third-party library from an app of this project the caller simply did not
  # pass — and those are the same string. Worse, the single-app arity has no app keys at all, so the
  # test is true for EVERY explicitly-imported base there and the marker never fired for the case it
  # exists for. The module name goes into the message instead: naming `model_utils.managers` lets a
  # reader dismiss a library in one glance, and naming `core.models` tells them which pair is
  # missing. A comment too many is recoverable; a model that vanished silently is not.
  #
  # A base that is a Django FIELD class bound from Django itself (#1041) — `class
  # CircuitRefField(CharField)` after `from django.db.models import CharField` — makes this a custom
  # field, not a model with lost ancestry, so "if it is a model…" would be noise on every such class.
  # Only the report is suppressed; `unresolved` and `kind` are untouched.
  ancestry_lost = kind === :not_a_model && !isempty(unresolved) &&
                  !describes_a_model && !non_model && !poisoned &&
                  all(b -> !occursin('.', b), unresolved) &&
                  !any(b -> _is_field_class_base(st.scopes, app, b), unresolved)

  ci = _ClassInfo(kind, bases, parents, unresolved, mti_parent, mti_parent_ref, meta, is_auth, proxy,
                  ancestry_lost)
  st.info[key] = ci
  return ci
end

"""
    _django_class_graph(src) -> (classes, index, info)

Every module-level class in `src`, indexed by name and classified. `classes` keeps source order so
generated output is stable; `info[name]` is the [`_ClassInfo`](@ref).

Deliberately silent: classification emits no warnings, so `parse_class` can be called from a test
without side effects. The importer reads `info` and does the reporting.
"""
function _django_class_graph(model_py_string::AbstractString)
  stmts = _py_logical_lines(model_py_string)
  # No label and therefore no module keys: `_app_for_module` can never match, so import resolution
  # is inert and this path behaves exactly as it did when the index was one flat name→class table.
  return _django_graph_from_scopes([_app_scope("", nothing, stmts)], 1)
end

"""
    _django_graph_from_scopes(scopes, self) -> NamedTuple

Classify `scopes[self]`'s classes, resolving their bases and enum references across `scopes`.

`scopes` holds every app of the import run (#346); `self` says which one this graph is for. That is
what lets

```python
# core/models.py                       # imports/models.py
class TimeStampedModel(models.Model):  from core.models import TimeStampedModel
    class Meta: abstract = True        class ImportBatch(TimeStampedModel):
                                           note = models.CharField(max_length=40)
```

merge — a shared abstract base in a `core` app is one of the commonest shapes in a real Django
project, and importing the apps separately is exactly what `_inherited_unresolved`'s marker has been
telling people to stop doing since #341 ("import the app that defines them together with this one").

**Resolution follows the `import` statements, not the name (#370).** An app's own classes win, as
Django resolves an unqualified reference; anything else must have been imported by that module.
Matching purely by name meant a base one app inherited from a third-party library resolved against
an unrelated app's class of the same name — and when that class was concrete, the child was refused
as multi-table inheritance and its table vanished from the generated file. Adding an app to the
import removed a table from another app, which Python's per-module namespaces make impossible.

Cross-app inheritance still keeps Django's semantics rather than gaining new ones: an abstract base
merges its fields, and a CONCRETE base in another app — genuinely imported — is still multi-table
inheritance and still refused.

`index` and `info` describe **this app's own classes only**, name-keyed, which is what every caller
reading them by class name expects. The ancestor walkers cannot use a bare name (two apps may
declare one), so they read `byapp` and `resolved` instead: `byapp[(app, name)]` is the classified
info of any class the walk reached, and `resolved[(app, token)]` is the edge a base token took.

Two enum tables come back, and they are read under different rules (#512). `enums` is keyed by
**scope** — `(app, class)` or `(app, "")` — and the qualified fallback probes it against every app
in the statement's scope list. `enum_aliases` is keyed by **module-level binding** — `(app, token)`,
what an `import` statement bound in that app — and is consulted only for the app that WROTE the
statement, so a name one module bound never becomes reachable from another that did not.
"""
function _django_graph_from_scopes(scopes::Vector{_AppScope}, self::Int)
  st = _ClassifyState(scopes)
  classes = scopes[self].classes
  for c in classes
    _classify_class!(st, self, c)
  end

  # Own classes, source order, first-wins — the invariant `_build_class_index` relies on when it
  # indexes `graph.index[e.class]` without a guard.
  index = Dict{String, PyClass}()
  info = Dict{String, _ClassInfo}()
  for c in classes
    haskey(index, c.name) && continue
    index[c.name] = c
    info[c.name] = st.info[(self, c.name)]
  end

  # Enum scope, keyed by `(app, scope)` — a class name, or `""` for module level.
  #
  # The app half is not bookkeeping. Keyed by bare scope name, two apps that each declare a `Base`
  # with a nested `Phase` collapse into one entry, and `core.Base`'s own field silently takes
  # `shop.Base`'s members — a wrong enumeration in the schema with no marker anywhere. The base
  # resolved perfectly; only the scope table could not tell the two classes apart. `_enum_scopes`
  # hands back the `(app, name)` pairs it already resolved, so the lookup asks the right app.
  #
  # The MODULE scope of THIS app is the one place anything crosses: a top-level
  # `class Status(models.TextChoices)` referenced as `choices=Status.choices` is a Python name
  # lookup, so it is gated exactly like a base (#370). Every other app's module scope stays its own
  # and is reached only as an ancestor's, below.
  per_app = [_collect_enums(sc.classes) for sc in scopes]
  enums = Dict{Tuple{Int, String}, Dict{String, _PyEnum}}()
  for (i, t) in enumerate(per_app), (scope, members) in t
    enums[(i, scope)] = members
  end
  # A class addressed through a MODULE-LEVEL NAME — what `from core.models import Base as CoreBase`
  # binds (#425, completed by #512). `_lookup_enum`'s qualified fallback resolves `CoreBase.Status`
  # by looking the owner half up as a scope name, and `_collect_enums` keys a class scope by the
  # class's own declared name — which an import statement can make a different string entirely. So
  # the option was dropped, with a marker telling the reader to import a module they had already
  # imported.
  #
  # This is a SEPARATE table from `enums`, and that separation is the whole of #512. The two are
  # read under different rules:
  #
  #   * `enums` is keyed by SCOPE, and the qualified fallback probes it against the app half of the
  #     WHOLE scope list — which for a statement written in `shop` that inherits `Mixin` from
  #     `access` includes `access`. A module-level binding must not be reachable that way: `access`
  #     writing `Base as CoreBase` does not put `CoreBase` in `shop`'s namespace, Python raises
  #     `NameError` there, and resolving it is the "wrong enumeration through a name the source
  #     never mentions" failure #370 removed.
  #   * `enum_aliases` is keyed by BINDING, and is consulted only for the app that WROTE the
  #     statement. So the same entries can now be registered for every app rather than only `self`,
  #     and case (a) — an alias bound in a base's own module, whose statement is then merged into a
  #     child in another app — resolves, while the grandparent case above stays dropped.
  #
  # #425 registered these into `enums` under `a == self`, which is why the same statement resolved
  # when `core` was the app being imported and was dropped when `shop` was: alias entries live in the
  # graph of the app that wrote them, and only module scopes cross apps (see the copy loop in
  # `_import_django_apps`). Moving them here and dropping that guard is what makes one statement
  # give one answer.
  #
  # Two seeds, because a name can be bound and never used as a base:
  #
  #   1. `st.resolved` — every `(app, token)` edge the classifier actually took. This is the #425
  #      seed, minus `a == self`.
  #   2. `scopes[i].imports.names` — the module's own import table, for every app. `_resolve_base`
  #      already follows `as` aliases, re-export façades and star imports, so this needs no second
  #      reader. It covers case (b): a name imported but never used as a base anywhere, which
  #      `st.resolved` cannot know about, and which Python resolves without complaint.
  #
  # `token == pc.name` is NOT skipped any more. It was skipped in `enums` so the un-aliased
  # `Base.Status` form kept resolving through the ancestor entries alone and #402's contract stayed
  # untouched; here it cannot affect that, because this table is read strictly AFTER the existing
  # lookup fails. Keeping the entry is what lets a plainly imported `Base` — never used as a base —
  # resolve too, which is the same defect wearing a different spelling.
  #
  # `get!` throughout: never overwrite. A class an app declares itself outranks an import of that
  # name, as it does in Python and as `_resolve_base` already decides for bases.
  enum_aliases = Dict{Tuple{Int, String}, Dict{String, _PyEnum}}()
  for ((a, token), (pa, pc)) in st.resolved
    sc = get(enums, (pa, pc.name), nothing)
    sc === nothing || get!(enum_aliases, (a, token), sc)
  end
  for (i, sc_i) in enumerate(scopes), local_name in keys(sc_i.imports.names)
    r = _resolve_base(scopes, i, local_name)
    r === nothing && continue
    sc = get(enums, (r[1], r[2].name), nothing)
    sc === nothing || get!(enum_aliases, (i, local_name), sc)
  end
  mod_scope = Dict{String, _PyEnum}()
  own_mod = get(per_app[self], "", nothing)
  own_mod === nothing || merge!(mod_scope, own_mod)      # own declarations always win
  for local_name in keys(scopes[self].imports.names)
    haskey(mod_scope, local_name) && continue
    e = _resolve_enum(scopes, per_app, self, local_name, Set{Tuple{Int, String}}())
    e === nothing || (mod_scope[local_name] = e)
  end
  # A star import cannot be enumerated, so it contributes the other app's own module-level names.
  # Not its re-exports: those have no name here to ask about, and inventing the closure of every
  # star-imported app's imports would bind names the source never mentions.
  for mod in scopes[self].imports.stars
    a = _app_for_module(scopes, mod)
    (a === nothing || a == self) && continue
    src = get(per_app[a], "", nothing)
    src === nothing && continue
    for (n, e) in src
      haskey(mod_scope, n) || (mod_scope[n] = e)
    end
  end
  enums[(self, "")] = mod_scope

  return (classes = classes, index = index, info = info, enums = enums,
          enum_aliases = enum_aliases,
          scopes = scopes, self = self, byapp = st.info, resolved = st.resolved)
end

# The base resolver's walk, for a module-level enumeration instead of a class: own declarations, then
# named imports, following a re-export façade exactly as `_resolve_imported` does.
#
# Kept as a second function rather than one generic because the tables differ — `own` versus the `""`
# scope of `_collect_enums` — but the RULES must not drift. They did in the first cut of #370: a base
# behind `shop → access → core` resolved and the enum behind the same façade did not, and the marker
# then told the reader to import a module they had already imported.
function _resolve_enum(scopes::Vector{_AppScope}, per_app, idx::Int, token::String,
                       seen::Set{Tuple{Int, String}})
  (idx, token) in seen && return nothing
  push!(seen, (idx, token))
  imp = scopes[idx].imports
  entry = get(imp.names, token, nothing)
  if entry !== nothing
    (mod, origin) = entry
    a = _app_for_module(scopes, mod)
    a === nothing && return nothing          # bound to something outside the app set
    src = get(per_app[a], "", nothing)
    src !== nothing && haskey(src, origin) && return src[origin]
    return _resolve_enum(scopes, per_app, a, origin, seen)
  end
  for mod in imp.stars
    a = _app_for_module(scopes, mod)
    a === nothing && continue
    src = get(per_app[a], "", nothing)
    src !== nothing && haskey(src, token) && return src[token]
    r = _resolve_enum(scopes, per_app, a, token, seen)
    r === nothing || return r
  end
  return nothing
end

# ── Django `TextChoices` / `IntegerChoices` (#342) ───────────────────────────────────────────────
# `choices=Status.choices` used to parse to the literal STRING "Status.choices", and
# `default=Status.DRAFT` to "Status.DRAFT". CharField then validated the default against the choices
# and threw FieldValidationError, which propagated out of `process_class_fields!` and killed the
# ENTIRE import — every other model in the file lost, output a stack trace.
#
# The enum classes were already being parsed: #340 put a nested `class Status(models.TextChoices)`
# into `PyClass.nested`, and `_lift_meta!` only ever removes `Meta`. This is the seam that consumes
# them.

# Bases that make a class a Django enumeration. Kept separate from `_NON_MODEL_BASES` — that list
# says "not a table", this one says "a symbol table entry" — but every entry here is also on it, so
# an enum is still never emitted as a model.
const _CHOICES_BASES = ("models.TextChoices", "TextChoices",
                        "models.IntegerChoices", "IntegerChoices",
                        "models.Choices", "Choices")

"""
    _PyEnum

One Django enumeration recovered from source: its `name` and its `members` as
`(MEMBER, value, label)`.

`value` is kept as the raw source text rather than parsed here, so the consumer can both test it
(`_is_py_literal`) and convert it (`parse_value`) — an `IntegerChoices` member stays `1` until
something asks for it. `label` is derived Django-style when omitted.

Text and Integer enums are deliberately NOT distinguished: `parse_choices` stringifies either, and
`CharField` coerces an `Int` default, so both land identically. A field recording which kind it was
would be written and never read.
"""
struct _PyEnum
  name::String
  members::Vector{Tuple{String, String, String}}
end

# Django derives an omitted label from the member name: `IN_PROGRESS` -> "In Progress".
_django_enum_label(member::AbstractString)::String = titlecase(replace(String(member), "_" => " "))

# ── One Python string literal: the balance test and the unquoter (#497) ───────────────────────────
# These two are the Python twins of `introspection.jl`'s `_quoted_literal` / `_unquote_literal`
# (#475), and they are deliberately NOT that pair reused. The balance question has a different answer
# in each language: SQL doubles an interior quote (`'it''s'` is one literal meaning `it's`), while
# Python BACKSLASH-escapes it (`'it\\'s'`) and reads `'it''s'` as two ADJACENT literals concatenated,
# meaning `its`. Handing Python text to the SQL predicate therefore accepts a concatenation as one
# literal — the very defect being fixed — so the convention is spelled out here instead of inherited.
#
# True when `s` is ONE Python string literal. False for a CONCATENATION (`'a' + 'b'`), whose first
# and last characters merely happen to be quotes — which `startswith`/`endswith` could never tell
# apart, and which `parse_value` therefore unquoted to the mangled `a' + 'b` and stored as a default.
# Also false for a triple-quoted string, whose interior quotes are undoubled and unescaped, and for a
# LONE quote — which satisfied both `startswith` and `endswith`, and which the byte slice then
# reduced to the empty string in silence.
#
# A LINEAR SCAN, and not the `r"^'(?:[^'\\]|\\.)*'$"` pair `_is_py_literal` used to carry inline.
# That alternation recurses per character in PCRE and throws `PCRE.exec error: JIT stack limit
# reached` at ~43_700 characters — an uncaught `ErrorException` out of `parse_value`, which would
# abort the entire import over one long `TextField` default. That is the failure mode #497 exists to
# remove, so trading it for a different door into the same room is not a fix. `introspection.jl`'s
# `_quoted_literal` (#475) walks the same way and for the same reason; only the escape rule differs.
function _py_quoted_literal(s::AbstractString)::Bool
  t = strip(s)
  ncodeunits(t) >= 2 || return false
  q = first(t)
  (q == '"' || q == '\'') || return false
  last(t) == q || return false          # cheap reject before walking
  last_i = lastindex(t)
  i = nextind(t, firstindex(t))
  while i <= last_i
    c = t[i]
    if c == '\\'
      j = nextind(t, i)
      # A trailing backslash escapes the CLOSING quote, so the literal never terminates: `'tail\`.
      j > last_i && return false
      i = nextind(t, j)                 # skip the escaped character, whatever it is
      continue
    end
    # An unescaped delimiter ends the literal. Only the final character may do so — anywhere else
    # and what follows is a second literal or an operator, i.e. an expression.
    c == q && return i == last_i
    i = nextind(t, i)
  end
  return false                          # ran off the end without closing
end

# The single-character backslash escapes Python defines. Deliberately NOT `Base.unescape_string`:
# Julia's `\xHH` is a BYTE (it can build invalid UTF-8), Python's is a code point, and Julia decodes
# octal `\101` where a Python `\0` followed by digits would then collide with it.
const _PY_SIMPLE_ESCAPES = Dict{Char, Char}(
  '\\' => '\\', '\'' => '\'', '"'  => '"',
  'n'  => '\n', 'r'  => '\r', 't'  => '\t',
  'a'  => '\a', 'b'  => '\b', 'f'  => '\f', 'v' => '\v',
)

# Decode the escapes above; leave every OTHER backslash sequence — `\xHH`, `\uXXXX`, `\UXXXXXXXX`,
# `\N{…}` and octal `\ooo` — byte-for-byte as written, backslash included.
#
# That boundary is a choice, not an oversight. A half-decoded value is the silent-wrong-data outcome
# this importer exists to prevent, and the numeric forms are the ones where a hand-rolled decoder can
# be wrong (surrogates, invalid code points, the octal/`\0` ambiguity). Leaving them visible in the
# generated file is recoverable; guessing them is not. A `models.py` reaching PormG carries accented
# text far more often than it carries `caf\u00e9` — and accented text needs no escape at all.
function _py_unescape(s::AbstractString)::String
  occursin('\\', s) || return String(s)     # the overwhelmingly common case, untouched
  out = IOBuffer()
  i = firstindex(s)
  stop = lastindex(s)
  while i <= stop
    c = s[i]
    # `i < stop` is "a character follows": a trailing lone backslash is data, not an escape.
    if c == '\\' && i < stop
      j = nextind(s, i)
      rep = get(_PY_SIMPLE_ESCAPES, s[j], nothing)
      if rep === nothing
        # Unknown escape: emit the backslash and let the loop re-read its follower normally, so
        # `\u00e9` survives whole rather than losing its backslash.
        print(out, c)
        i = j
        continue
      end
      print(out, rep)
      i = nextind(s, j)
      continue
    end
    print(out, c)
    i = nextind(s, i)
  end
  return String(take!(out))
end

# Does `s` OPEN like a Python string literal — a quote, or one of Python's `f`/`r`/`b`/`u` prefixes
# and then a quote? Paired with `_py_quoted_literal`, this is what separates "meant to be a string
# and is not one PormG can read" from "not a string at all", so that only the first is reported.
#
# The prefixed forms are deliberately in: an f-string's value depends on names that exist at runtime
# and nowhere in a `models.py`, and a raw or bytes literal has escape rules of its own. Each is a
# string whose VALUE this importer cannot know — the same standing as a concatenation, and the same
# treatment. No valid Python name opens this way, so there is no legitimate value to catch by
# mistake: `uuid.uuid4` consumes its two leading `u`s and then finds `i`, not a quote.
function _py_opens_string(s::AbstractString)::Bool
  t = strip(s)
  isempty(t) && return false
  stop = lastindex(t)
  i = firstindex(t)
  consumed = 0
  while consumed < 2 && i <= stop && t[i] in ('f', 'F', 'r', 'R', 'b', 'B', 'u', 'U')
    i = nextind(t, i)
    consumed += 1
  end
  return i <= stop && (t[i] == '"' || t[i] == '\'')
end

# Does the value read as a CALL — `uuid.uuid4()`, `os.getenv('X')`, `Decimal('0.00')`? A name (dotted
# or not) followed by an argument list, and nothing after it.
#
# This is the third discriminator in the same family as `_py_opens_string` and `_py_quoted_literal`,
# and it exists because a call fell between the two reports that already existed (#501): the dotted
# `default=` report is gated on `_ENUM_REF_RE`, which rejects anything containing a paren, and #497's
# report requires the value to OPEN like a string, which `uuid.uuid4()` does not. So the source text
# became the stored default with neither channel saying so — and on `TextField` and `CharField`
# without `choices` the string is ACCEPTED, which is `DEFAULT 'uuid.uuid4()'` in a later `migrate()`.
#
# Deliberately not folded into `_ENUM_REF_RE`: that regex gates enum RESOLUTION, and widening it
# would start sending call expressions through the enum lookup to be reported as enumerations —
# the exact wrong-diagnostic failure `_looks_like_enum_attr` was added to stop.
_py_looks_like_call(s::AbstractString)::Bool =
  (t = strip(s); occursin(r"^[A-Za-z_][\w.]*\s*\(", t) && endswith(t, ")"))

# The one call whose value the importer knows (#1967): `Decimal('<text>')` or `decimal.Decimal('<text>')` with exactly
# one string literal, Django's usual `DecimalField` default. Returns the literal's text when the decimal reader
# (`Models._decimal_of_text`, the one `DecimalField(default=)` uses) reads it, else `nothing`, and the value stays a
# call, reported and dropped like any other: `Decimal(0.1)` (a float's value, not its text), `Decimal(x)`, a keyword
# argument, a second argument, a prefixed literal.
const _PY_DECIMAL_CALL_RE = r"^(?:decimal\.)?Decimal\s*\((.*)\)$"s
function _py_decimal_call_text(s::AbstractString)::Union{String, Nothing}
  m = match(_PY_DECIMAL_CALL_RE, strip(s))
  m === nothing && return nothing
  arg = strip(something(m.captures[1], ""))
  length(_py_split_top(arg, ',')) == 1 || return nothing
  _py_quoted_literal(arg) || return nothing
  text = _py_unquote(arg)
  Models._decimal_of_text(text) === nothing && return nothing
  return text
end

# The content of one Python string literal (as judged by `_py_quoted_literal`), escapes decoded.
#
# `nextind`/`prevind`, never `s[2:end-1]` (#475, #497). Those are BYTE offsets, so `end-1` lands on a
# UTF-8 continuation byte whenever the character before the closing quote is multibyte — and
# `default='São José'` then raised `StringIndexError` from inside `parse_value`, aborting the whole
# import over one ordinary Brazilian fixture. `'Räikkönen'` is the near-miss that let this survive a
# read-through: it ends in an ASCII `n`, so the byte slice happens to land correctly.
function _py_unquote(s::AbstractString)::String
  t = strip(s)
  inner = ncodeunits(t) == 2 ? "" : t[nextind(t, firstindex(t)):prevind(t, lastindex(t))]
  return _py_unescape(inner)
end

# True when the text is a plain Python literal the importer can carry into PormG. Anything else —
# `auto()`, `uuid.uuid4()`, a concatenation — is an expression whose VALUE this importer cannot know.
# Keeping such a value verbatim is worse than dropping it: `CAR = auto()` gives every member the
# string "auto()", which is duplicate values that then PASS validation because the default is
# literally in the set.
function _is_py_literal(v::AbstractString)::Bool
  t = strip(v)
  isempty(t) && return false
  t in ("None", "True", "False") && return true
  _py_number(t) === nothing || return true
  # A quoted string, with no unescaped quote of the same kind inside it.
  return _py_quoted_literal(t)
end

"""
    _py_number(t) -> Union{Int, Float64, Nothing}

The NUMBER a Python numeric literal denotes, or `nothing` if `t` is not one.

Denotes, not spells. Django stores what the literal means: `THOUSAND = 1_000` is the integer 1000 and
`THIRTYONE = 0x1F` is 31, so carrying the source text into `choices` and `default` declares an
enumeration no row can ever match. Both halves are wrong identically, which is precisely why
`CharField`'s default-in-choices validation passes and nothing is reported — a silent wrong value,
the one outcome this importer exists to prevent.

Handles Python's `_` digit separators, hex/octal/binary, exponents and a leading sign.
"""
function _py_number(t::AbstractString)::Union{Int, Float64, Nothing}
  s = replace(String(strip(t)), "_" => "")
  isempty(s) && return nothing
  m = match(r"^([+-]?)0([xXoObB])([0-9a-fA-F]+)$", s)
  if m !== nothing
    c = lowercase(m.captures[2])
    v = tryparse(Int, m.captures[3]; base = c == "x" ? 16 : c == "o" ? 8 : 2)
    v === nothing && return nothing
    return m.captures[1] == "-" ? -v : v
  end
  occursin(r"^[+-]?\d+$", s) && return tryparse(Int, s)
  occursin(r"^[+-]?(?:\d+\.\d*|\.\d+|\d+)(?:[eE][+-]?\d+)?$", s) && return tryparse(Float64, s)
  return nothing
end

# The text PormG should STORE for an enum member's value: a number in canonical form, or the
# quote-stripped literal.
function _py_scalar_text(v::AbstractString)::String
  n = _py_number(v)
  return n === nothing ? _strip_py_quotes(v) : string(n)
end

# `_("Blue")` / `gettext_lazy("Blue")` — the standard i18n spelling for a label. The wrapper carries
# no schema meaning, so the string inside it is the label; leaving it wrapped put `_("Blue")` into
# the generated file as the display text.
const _GETTEXT_CALL_RE = r"^(?:_|gettext|gettext_lazy|ugettext|ugettext_lazy)\s*\(\s*(.*?)\s*,?\s*\)$"

function _unwrap_gettext(s::AbstractString)::String
  m = match(_GETTEXT_CALL_RE, strip(s))
  return m === nothing ? String(strip(s)) : String(strip(m.captures[1]))
end

_is_enum_class(cls::PyClass)::Bool = any(b -> b in _CHOICES_BASES, _class_bases(cls))

"""
    _parse_enum(cls) -> _PyEnum

Read an enum class body into members.

Accepts all three Django spellings: `MEMBER = "VALUE", "Label"`, `MEMBER = "VALUE"` (label derived),
and the integer form `MEMBER = 1, "Label"`. A `__dunder__` name is skipped — Django's `__empty__`
declares the blank choice, which is not a member. Method bodies never reach here: `_py_classes`
already excludes `def` frames.
"""
function _parse_enum(cls::PyClass)::_PyEnum
  members = Tuple{String, String, String}[]
  for s in cls.body
    parts = _split_top_level_assign(s.text)
    parts === nothing && continue
    name, rhs = parts
    Base.isidentifier(name) || continue
    startswith(name, "__") && continue
    toks = split_field_options(rhs)
    isempty(toks) && continue
    value = String(strip(toks[1]))
    isempty(value) && continue
    label = length(toks) >= 2 ? String(strip(toks[2])) : ""
    # A label that is not a plain literal after unwrapping — `_("a") + _("b")`, an f-string, a
    # conditional — cannot be read, so fall back to the name Django itself would derive rather than
    # putting a fragment of Python into the generated file as display text. Only the LABEL degrades
    # this way; a non-literal VALUE is reported and drops the option, because a value is schema.
    unwrapped = isempty(label) ? "" : _unwrap_gettext(label)
    label_text = if isempty(label) || !_is_py_literal(unwrapped)
      _django_enum_label(name)
    else
      _strip_py_quotes(unwrapped)
    end
    push!(members, (String(name), value, label_text))
  end
  return _PyEnum(String(cls.name), members)
end

"""
    _collect_enums(classes) -> Dict{String, Dict{String, _PyEnum}}

Every enum in the file, keyed by OWNING class and then by enum name. `""` is the module-level scope.

Scoped rather than flat on purpose: two models may each nest a `Status` with different members, and
a flat table would silently give both the last one parsed.
"""
function _collect_enums(classes::Vector{PyClass})::Dict{String, Dict{String, _PyEnum}}
  out = Dict{String, Dict{String, _PyEnum}}()
  module_scope = Dict{String, _PyEnum}()
  for c in classes
    if _is_enum_class(c)
      module_scope[c.name] = _parse_enum(c)
      continue
    end
    nested = Dict{String, _PyEnum}()
    # Recursive, not one level: `class Outer: class Inner: class Status(TextChoices)` is legal, and
    # scanning only the roots' direct children reported such an enum as "not defined in this file"
    # while it sat two lines away.
    _collect_nested_enums!(nested, c)
    isempty(nested) || (out[c.name] = nested)
  end
  isempty(module_scope) || (out[""] = module_scope)
  return out
end


# Recursive, and each enum is registered under EXACTLY the name Python would bind it to: its path
# relative to the model. A direct child is `Phase`; one nested a level deeper is
# `Cluster.Phase`, and only that — because `Phase` alone is not in the model body's namespace.
#
# Registering the bare name as well looked harmless and was not: a module-level `Phase` is what
# Python actually resolves in the model body, and an invented bare key for a deep enum SHADOWED it,
# because `_lookup_enum` searches the class scope before the module scope. The field then imported
# the wrong enumeration in complete silence, with a marker claiming the real member did not exist.
function _collect_nested_enums!(into::Dict{String, _PyEnum}, cls::PyClass, prefix::AbstractString = "")
  for n in cls.nested
    if _is_enum_class(n)
      into[string(prefix, n.name)] = _parse_enum(n)
    else
      _collect_nested_enums!(into, n, string(prefix, n.name, "."))
    end
  end
  return into
end

"""
    _enum_scopes(graph, app, class_name) -> Vector{Tuple{Int, String}}

The scopes an enum reference written inside `(app, class_name)` may name, as `(app, scope)` in
precedence order: the class itself, then that class's OWN module, then its ABSTRACT BASES (ancestors
first, depth-first — so a deeper base can outrank a nearer one, unlike Python's C3 order; that only
ever matters inside the leniency described below, where every shape is a `NameError` in Python
anyway).

**Bases rank BELOW the module on purpose.** Python's class body resolves a bare name against the
enclosing module, never against a base class — `class C(B): x = Status` is a `NameError` unless
`Status` is module-level, because base attributes are not in the class body's namespace. So a
module-level `Status` has to win over a base-nested one of the same name; ranking bases first
silently imported the wrong enumeration, in a single app, with no marker (#402).

The base entries stay in the list for two narrower jobs. One is legitimate: `_lookup_enum`'s
qualified fallback resolves `Base.Status` by looking up `Status` inside the scope named `Base` —
`Base.Status.choices` IS valid Python, since attribute access on the base is not name lookup. That
fallback scans this list for its **app** half only, so what it needs is the base's APP to appear
here, not the base's own entry; the two coincide except when the base lives in another app, which is
exactly when it matters. That covers the base addressed by its OWN name only — a base reached through
a name the module IMPORTED is served instead by the separate `enum_aliases` table built in
`_django_graph_from_scopes` (#425, #512), which `_lookup_enum` consults for the statement's own app
alone, because a module-level binding is not anything this ancestor walk knows about. The other is a
deliberate leniency: a bare name
that matches nothing in the owner's class or module still falls through to a base's nested enum,
where Python would raise `NameError`. That is narrower than what it replaced (before, bases outranked
the module outright) and it fails toward resolving rather than toward a wrong-value silent import,
but it is not Python's rule and a stricter pass would drop it.

The owner is a parameter, not `graph.self`, because a class's field statements do not all come from
one module. `_inherited_statements` merges an abstract base's statements into the child, and that
base may live in another app — so the list is built per STATEMENT, keyed by where the statement was
written, and `process_class_fields!` resolves each one under its own list. Python binds a name in
the module the statement appears in; this mirrors that (#402).

A base declaring both `class Status(TextChoices)` and a field using it — mainstream Django — is no
longer what the base entries are for. That case is served by the owner tag: the merged statement's
list *starts* at `(base_app, base_name)`, so the enum is found in the base's own class scope without
consulting any ancestor entry. Before the tag existed the child had to borrow its ancestors' scopes
to see it, and the importer otherwise reported "not defined in this file" about an enum three lines
above the field.

There is no tail of other apps' MODULE scopes, and that omission is deliberate. A merged statement
arrives with `app` already set to the module it came from, so `(app, "")` IS its module scope; and a
statement written in the CHILD must not see an ancestor's module at all — Python raises `NameError`
there, since the child never imported the name (#402, case (e)).

Every entry carries the app it belongs to. Two apps may each declare a `Base` with a nested
`Phase`, and a scope list of bare names could not say which one a merged statement meant.

Cheap to call but not free — it walks the ancestor graph — and a class's statements come from only a
handful of owners, so `_import_django_apps` builds one list per distinct owner and hands
`process_class_fields!` the map to read per statement.
"""
function _enum_scopes(graph, app::Int, class_name::AbstractString)::Vector{Tuple{Int, String}}
  out = Tuple{Int, String}[(app, String(class_name))]
  ancestors = Tuple{Int, String}[]
  seen = Set{Tuple{Int, String}}()
  function walk(a::Int, cname::String)
    key = (a, cname)
    key in seen && return
    push!(seen, key)
    ci = get(graph.byapp, key, nothing)
    ci === nothing && return
    for b in ci.parents
      r = get(graph.resolved, (a, b), nothing)
      r === nothing && continue
      (pa, pc) = r
      (pa, pc.name) in seen && continue
      # The scope key is the ancestor's OWN name, because that is how `_collect_enums` keys a class
      # scope — not the token the child referred to it by, which an `as` alias makes a different
      # string entirely.
      push!(ancestors, (pa, pc.name))
      walk(pa, pc.name)
    end
    return
  end
  walk(app, String(class_name))
  push!(out, (app, ""))                        # the owner's own module outranks any base's scope
  append!(out, ancestors)                      # bases last — see below
  return out
end

"""
    _lookup_enum(enums, aliases, scopes, ref) -> Union{_PyEnum, Nothing}

Resolve an enum NAME against an ordered list of `(app, scope)` keys. First match wins, so a nested
enum shadows a module-level one of the same name — Python's own rule. A qualified `Owner.Status` is
accepted last, since Django permits addressing a nested enum through its owner.

The qualified form is tried against the apps already in `scopes` and no others: `Owner` is a name in
one of those modules, so widening the search to every app would resolve it in a module the source
cannot see — the flat-table defect one level down.

`aliases` is the last resort, and it is read under a STRICTER rule than the pass above it, not a
looser one (#512). The scope pass reuses the app half of every entry in `scopes`; this one uses
`scopes[1]` alone — the app the statement was WRITTEN in, which `_enum_scopes` seeds the list with.
That is what makes `enum_aliases` safe to populate for every app at once:

  * an alias a base's own module bound resolves for a child in another app, because the merged
    statement carries its origin as `scopes[1]` (#402) — the same statement then gives the same
    answer wherever it is merged, which was the whole complaint;
  * an alias some OTHER module bound stays unreachable. A statement written in `shop` that inherits
    `Mixin` from `access` has `access` in `scopes`, so the pass above would find a binding `access`
    wrote — `shop` never wrote it, Python raises `NameError` there, and resolving it is #370's
    defect one level down. `scopes[1]` is `shop`, and `access`'s entry is never consulted.

Reachability stays narrow in the other direction too: the first pass walks `scopes` against `enums`
only, so a bare `Status` can never resolve through a binding. Only a reference the source wrote with
a dot reaches here.
"""
function _lookup_enum(enums, aliases, scopes::Vector{Tuple{Int, String}},
                      ref::AbstractString)::Union{_PyEnum, Nothing}
  for s in scopes
    scope = get(enums, s, nothing)
    scope === nothing && continue
    haskey(scope, ref) && return scope[ref]
  end
  idx = findlast('.', ref)
  if idx !== nothing
    owner = String(ref[firstindex(ref):prevind(ref, idx)])
    inner = ref[nextind(ref, idx):end]
    self = isempty(scopes) ? nothing : scopes[1][1]
    # Own app first — its declared scopes, then its module bindings — and only then every other app
    # in the list. That order is Python's, and getting it wrong is a SILENT wrong enumeration rather
    # than a miss, which is why it is spelled out as three passes instead of one loop.
    #
    # The case that fixes it: `shop` writes `from core.models import Base as Decoy`, and `core` also
    # DECLARES a class `Decoy` with a different `Status`. `Decoy` is a name in `shop`'s module bound
    # to `Base`, so `Decoy.Status` is `Base`'s. Consulting the bindings after the all-apps loop finds
    # `core`'s real `Decoy` first and imports the wrong members in silence — the exact failure the
    # design check rejected during #425, reintroduced from the other side.
    for (a, _) in scopes
      a == self || continue
      scope = get(enums, (a, owner), nothing)
      scope === nothing && continue
      haskey(scope, inner) && return scope[inner]
    end
    if self !== nothing
      scope = get(aliases, (self, owner), nothing)
      scope === nothing || (haskey(scope, inner) && return scope[inner])
    end
    for (a, _) in scopes
      a == self && continue
      scope = get(enums, (a, owner), nothing)
      scope === nothing && continue
      haskey(scope, inner) && return scope[inner]
    end
  end
  return nothing
end

# ── Walking the abstract-ancestor chain ──────────────────────────────────────────────────────────
# Every helper below follows `_ClassInfo.parents`, and none of them can do it with a bare class
# name. `graph.info` describes THIS app's own classes; a parent token is a name in the CHILD's
# module, two apps may each declare a `Base`, and an `as` alias makes the token differ from the
# class's own name. So they read `graph.resolved[(app, token)]` — the edge classification actually
# took — and `graph.byapp[(app, name)]`, which covers every class the walk reached, in any app.
#
# #612: a section banner goes ABOVE the docstring of the first function it introduces. Sitting
# between them — even with a blank line after it — detached this docstring silently.
"""
    _inherited_statements(graph, cls) -> Vector{Tuple{Tuple{Int, String}, PyStmt}}

The field statements `cls` inherits from its abstract bases, ancestors first, each **tagged with the
`(app, class)` it was written in**. Concatenating these before the class's own body is the whole
merge: `process_class_fields!` writes into a `Dict`, so **last write wins** gives
child-overrides-parent for free.

The owner tag is what makes enum references resolve in the right module (#402). A base in `core` and
the child inheriting it in `shop` are two different namespaces, and Python binds a name in the module
the statement appears in — so the merged statement has to carry `core` with it rather than adopt the
child's scopes. The origin was always available here (`graph.resolved` hands back the owning app);
it used to be discarded one line later.

Bases are walked in **reverse** declaration order, because Python resolves `class C(A, B)` left to
right — A must win, so A's statements have to be written last.
"""
function _inherited_statements(graph, cls::PyClass)::Vector{Tuple{Tuple{Int, String}, PyStmt}}
  out = Tuple{Tuple{Int, String}, PyStmt}[]
  seen = Set{Tuple{Int, String}}()
  function walk(a::Int, c::PyClass)
    ci = get(graph.byapp, (a, c.name), nothing)
    ci === nothing && return
    for b in Iterators.reverse(ci.parents)
      r = get(graph.resolved, (a, b), nothing)
      r === nothing && continue
      (pa, pc) = r
      (pa, pc.name) in seen && continue
      push!(seen, (pa, pc.name))
      walk(pa, pc)
      # `(pa, pc.name)` is the ancestor's OWN app and name — the module its statements were written
      # in, and the scope key `_collect_enums` used for its nested enums.
      for s in pc.body
        push!(out, ((pa, pc.name), s))
      end
    end
    return
  end
  walk(graph.self, cls)
  return out
end

# Django's `AbstractUser` columns reach a class through an abstract base too:
# `class BaseUser(AbstractUser): class Meta: abstract = True` then `class User(BaseUser)`.
function _inherits_auth_user(graph, cls::PyClass)::Bool
  function walk(a::Int, c::PyClass, seen::Set{Tuple{Int, String}})::Bool
    key = (a, c.name)
    key in seen && return false
    push!(seen, key)
    ci = get(graph.byapp, key, nothing)
    ci === nothing && return false
    ci.is_auth_user && return true
    for b in ci.parents
      r = get(graph.resolved, (a, b), nothing)
      r === nothing && continue
      walk(r[1], r[2], seen) && return true
    end
    return false
  end
  return walk(graph.self, cls, Set{Tuple{Int, String}}())
end

"""
    _effective_meta(graph, cls) -> Dict{String, String}

The `Meta` options that apply to `cls`.

Django installs an abstract base's **whole** `Meta` on a child that declares none of its own,
resetting `abstract` as it does. Two keys are withheld:

- `abstract`, because Django resets it — inheriting it would emit no table for the child either.
- `db_table`, because inheriting it points every child of one base at a single table. Django does
  inherit it; that is a documented Django footgun rather than something to reproduce, so the caller
  warns instead.

Everything else carries through, including options with no PormG equivalent — otherwise an
`ordering` declared on the base would be dropped without the report the child's own `ordering` gets.
The same rule is what makes a base's `indexes` (#347) reach the child at all, rather than only the
one the child spells out itself.
"""
const _META_KEYS_NOT_INHERITED = ("abstract", "db_table")

function _effective_meta(graph, cls::PyClass)::Dict{String, String}
  b = _inherited_meta_base(graph, cls)
  b === nothing && return graph.byapp[(graph.self, cls.name)].meta
  pm = graph.byapp[(b[1], b[2].name)].meta
  return Dict{String, String}(k => v for (k, v) in pm if !(k in _META_KEYS_NOT_INHERITED))
end

"""
    _inherited_meta_base(graph, cls) -> Union{Tuple{Int, PyClass}, Nothing}

The abstract base whose `Meta` Django installs on `cls`, as `(owning app, class)`: the nearest
ancestor declaring a `Meta` block at all. `nothing` when `cls` declares its own, or when no ancestor
has one. The owning app travels with the class because a bare name cannot address it — see the
ancestor-walk note above.

One walk, used by BOTH consumers — `_effective_meta` and the withheld-`db_table` report. They used
to walk separately and disagree: the reporter climbed the whole chain while `_effective_meta`
stopped at the first match, so a grandparent's `db_table` was reported as withheld from a child that
would never have inherited it (Django resolves `Meta` to one class, not a merge of the chain).

Gated on whether a Meta BLOCK was declared, not on whether it yielded options: `class Meta:`
carrying only a docstring is still a declaration, and Django does not inherit past one.
"""
function _inherited_meta_base(graph, cls::PyClass)::Union{Tuple{Int, PyClass}, Nothing}
  isempty(cls.meta) || return nothing
  seen = Set{Tuple{Int, String}}()
  function walk(a::Int, c::PyClass)::Union{Tuple{Int, PyClass}, Nothing}
    ci = get(graph.byapp, (a, c.name), nothing)
    ci === nothing && return nothing
    for b in ci.parents
      r = get(graph.resolved, (a, b), nothing)
      r === nothing && continue
      (pa, pc) = r
      (pa, pc.name) in seen && continue
      push!(seen, (pa, pc.name))
      isempty(pc.meta) || return (pa, pc)
      w = walk(pa, pc)
      w === nothing || return w
    end
    return nothing
  end
  return walk(graph.self, cls)
end

"""
    _inherited_unresolved(graph, cls) -> Vector{Tuple{String, Int}}

Bases that neither `cls` nor any of its abstract ancestors could resolve, each with the index of the
app whose `models.py` actually declares the class carrying that base.

An abstract base with its own unresolvable base (`class Audited(TimeStampedModel)` with
`abstract = True`) loses columns exactly as the child would, but the base emits nothing — so without
walking the chain its gap reaches the generated file with no marker at all.

The owning app travels with the token because the walk crosses apps: an unresolved base found on
`core.Audited` while emitting `shop.SeasonTicket` needs its `import` line in **`core`**, and advice
pointing at `shop` would be advice that cannot work.
"""
function _inherited_unresolved(graph, cls::PyClass)::Vector{Tuple{String, Int}}
  out = Tuple{String, Int}[]
  seen = Set{Tuple{Int, String}}()
  function walk(a::Int, c::PyClass)
    ci = get(graph.byapp, (a, c.name), nothing)
    ci === nothing && return
    for b in ci.unresolved
      any(t -> first(t) == b, out) || push!(out, (b, a))
    end
    for b in ci.parents
      r = get(graph.resolved, (a, b), nothing)
      r === nothing && continue
      (pa, pc) = r
      (pa, pc.name) in seen && continue
      push!(seen, (pa, pc.name))
      walk(pa, pc)
    end
    return
  end
  walk(graph.self, cls)
  return out
end

# The fix to suggest for a base nothing in the run defines, in the vocabulary of the arity in use.
# Conditional on purpose: the same marker covers a base from a third-party library, where there is
# no app to add and nothing to do, and an unconditional "add the app" would be advice that cannot be
# followed.
_resolve_base_advice(label)::String =
  label === nothing ?
    "if that module is an app of this project, pass every app as \"<app_label>\" => " *
    "\"<models.py>\" pairs so a base in another app is merged." :
    "if that module is an app of this project, add it to the pair list."

"""
    _bound_module_note(graph, bases) -> String

`", imported from 'model_utils.managers'"` when the module bound these names from somewhere the
import table records, or a phrase saying nothing in the run defines them.

This is what replaced *suppressing* the skip marker for a name bound outside the app set. The two
things that test conflates — a third-party library, and an app of this project the caller did not
pass — are the same string, and the caller is the only one who can tell them apart. Printing the
module lets them: `model_utils.managers` is dismissed at a glance, `core.models` says which pair is
missing.
"""
function _bound_module_note(graph, bases::Vector{String})::String
  mods = String[]
  for b in bases
    entry = get(graph.scopes[graph.self].imports.names, b, nothing)
    entry === nothing && continue
    entry[1] in mods || push!(mods, entry[1])
  end
  isempty(mods) && return ", which nothing in this import defines and this models.py does not import"
  return ", imported from " * join(("'$(m)'" for m in mods), ", ") *
         ", which nothing in this import defines"
end

"""
    _declaring_apps_hint(graph, bases) -> String

A sentence naming the other apps of this run that DECLARE a class of one of these names, or `""`.

Since #370 a base resolves across apps only when the module imported it, so two very different
situations would otherwise print the same marker: a base nothing in the project defines, and a base
another app defines but this one never imported. The fixes differ — one wants a pair added to the
call, the other an `import` line in the source — and only naming the app tells them apart. This is
the part of the issue's "improve the marker" option worth keeping once the lookup itself is fixed.

It states only what the import table can back, because the two shapes want different advice and a
guess told users something false in testing:

- the name was never imported → the fix is an `import` line;
- the name WAS imported, from a module outside the app set (`from library.base import BaseReport`)
  → there is nothing to fix, and the useful thing to say is that the two are simply different
  classes. This is #370's own shape, and "does not import it" would have been a plain lie.

A star import can bind the name invisibly, so nothing is claimed there at all. And `bases` carries
the app that declares the class holding the base — for an inherited gap that is an ancestor's app,
not the one being emitted, and advice naming the wrong module cannot work.
"""
function _declaring_apps_hint(graph, bases::Vector{Tuple{String, Int}})::String
  parts = String[]
  for (b, owner) in bases
    apps = String[]
    for (i, sc) in enumerate(graph.scopes)
      (i == owner || isempty(sc.label)) && continue
      haskey(sc.own, b) && push!(apps, sc.label)
    end
    isempty(apps) && continue
    sc = graph.scopes[owner]
    where = isempty(sc.label) ? "this file" : "app '$(sc.label)'"
    declared = "'$(b)' is declared by app" * (length(apps) == 1 ? " " : "s ") *
               join(("'$(a)'" for a in apps), ", ")
    entry = get(sc.imports.names, b, nothing)
    if entry !== nothing && _app_for_module(graph.scopes, entry[1]) === nothing
      # NOT "so they are different classes" — they may well be the same one. A qualified path can
      # fail to match an app that was handed over as SOURCE TEXT, because there is no location to
      # check the prefix against, and asserting difference there is simply false.
      push!(parts, declared * ", but $(where) imports it from '$(entry[1])', which this import " *
                   "could not match to any app — so they were not treated as the same class. If " *
                   "they are, pass that app by PATH so its package can be matched")
    elseif entry === nothing && isempty(sc.imports.stars)
      push!(parts, declared * ", but $(where) does not import it — add the import if that is what " *
                   "you meant")
    end
  end
  return isempty(parts) ? "" : " Note: " * join(parts, "; ") * "."
end

# An abstract base declaring `db_table` is a Django footgun the importer refuses to reproduce (see
# `_effective_meta`). Reported on each child that would have inherited it — which is exactly the one
# base `_inherited_meta_base` picks, not every ancestor in the chain.
function _abstract_db_table_base(graph, cls::PyClass)::Union{String, Nothing}
  b = _inherited_meta_base(graph, cls)
  b === nothing && return nothing
  return haskey(graph.byapp[(b[1], b[2].name)].meta, "db_table") ? b[2].name : nothing
end

"""
    parse_class(model_py_string) -> Vector{PyClass}

Recover the model classes this importer emits a table for.

Statement- and indentation-driven (#340): a field spanning several physical lines arrives intact,
a nested `class Status(models.TextChoices)` stays in `nested` instead of leaking into the parent's
fields, `class Meta:` is isolated in `meta`, and module-level code after the last class is ignored
rather than appended to it.

Base lists are **resolved**, not string-matched (#341): an abstract base contributes its fields to
its children and emits nothing itself, a proxy emits nothing, and a class whose bases this file does
not define is still imported (its missing ancestry is reported by the caller).
"""
function parse_class(model_py_string::String)::Vector{PyClass}
  graph = _django_class_graph(model_py_string)
  return filter(c -> _is_emitted(graph.info[c.name]), graph.classes)
end

# Split `text` on its first TOP-LEVEL `=` — not inside a string or bracket, and not part of a
# comparison operator. Returns `(lhs, rhs)` or `nothing`.
function _split_top_level_assign(text::AbstractString)
  st = _PyScan()
  i = firstindex(text)
  stop = lastindex(text)
  while i <= stop
    c = text[i]
    j = _py_step!(st, text, i)
    if c == '=' && st.depth == 0 && !_in_string(st)
      nxt = j <= stop ? text[j] : '\0'
      prv = i > firstindex(text) ? text[prevind(text, i)] : '\0'
      if nxt != '=' && !(prv in ('=', '<', '>', '!'))
        return (String(strip(text[firstindex(text):prevind(text, i)])), String(strip(text[j:end])))
      end
    end
    i = j
  end
  return nothing
end

const _FIELD_CALL_RE = r"^models\.(\w+)\s*\("
# Captures the final identifier of a dotted call target (`a.b.ArrayField(` → `ArrayField`). Used only
# to decide whether an unrecognised assignment is FIELD-shaped and therefore worth reporting.
const _CALL_TARGET_RE = r"^(?:[A-Za-z_]\w*\s*\.\s*)*([A-Za-z_]\w*)\s*\("

# Suffixes that make a call target a column declaration by name. `Key` is not optional: Django's
# relation family splits across both — `OneToOneField`/`ManyToManyField` end in `Field`, but
# `ForeignKey` does not, and `from django.db.models import ForeignKey` is a normal idiom (as is
# django-mptt's `TreeForeignKey`). Matching only `Field` left the single most important field type
# dropping in silence — exactly the hole this issue exists to close.
const _FIELD_NAME_SUFFIXES = ("Field", "Key")

"""
    _looks_like_a_field_call(rhs) -> Bool

True when `rhs` is a call whose target names a column type — `HStoreField(...)`, `ForeignKey(...)`,
`TreeForeignKey(...)`: a field imported directly instead of through `models.`.

Deliberately narrow. Warning on *every* unreadable call buried the one real finding under
`objects = SomeQuerySet.as_manager()`, `history = HistoricalRecords()` and other class-body
assignments that have no PormG equivalent — and a warning nobody reads is the silent drop this
issue exists to remove, wearing a hat.
"""
function _looks_like_a_field_call(rhs::AbstractString)::Bool
  m = match(_CALL_TARGET_RE, rhs)
  m === nothing && return false
  return any(sfx -> endswith(m.captures[1], sfx), _FIELD_NAME_SUFFIXES)
end

"""
    _match_field_statement(text) -> nothing | (name, type, args)

Recognise `name = models.Type(args)` in a logical statement. `type === nothing` means the statement
*is* an assignment but not a `models.X(...)` call — the caller decides whether that is worth
reporting. Replaces the old `field_regex`, which could not see past one physical line.

A django-stubs annotation (`name: str = models.CharField(...)`) is accepted: the annotation is
dropped and the field imported, rather than failing the identifier check and vanishing.
"""
function _match_field_statement(text::AbstractString)
  parts = _split_top_level_assign(text)
  parts === nothing && return nothing
  lhs, rhs = parts
  ann = findfirst(':', lhs)
  ann === nothing || (lhs = String(strip(lhs[firstindex(lhs):prevind(lhs, ann)])))
  Base.isidentifier(lhs) || return nothing
  m = match(_FIELD_CALL_RE, rhs)
  type = m === nothing ? _contrib_field_target(rhs) : String(m.captures[1])
  type === nothing && return (name = lhs, type = nothing, args = rhs)
  args = _balanced_group(rhs)
  args === nothing && return (name = lhs, type = nothing, args = rhs)
  return (name = lhs, type = type, args = args)
end

# `ArrayField` is the one type read through any call target, not just `models.` (#943): Django ships
# it in `django.contrib.postgres.fields`, so the idiomatic spelling is a bare `ArrayField(...)` (or
# `fields.ArrayField(...)` after `from django.contrib.postgres import fields`), which `_FIELD_CALL_RE`
# never matches. `SearchVectorField` (#1021) is the second, for the same reason: it lives in
# `django.contrib.postgres.search`. Only these names are widened — reading every bare `XField(...)` is
# #340's question, and `_looks_like_a_field_call` keeps reporting the rest.
const _POSTGRES_CONTRIB_FIELDS = ("ArrayField", "SearchVectorField")
function _contrib_field_target(rhs::AbstractString)::Union{String, Nothing}
  m = match(_CALL_TARGET_RE, rhs)
  return m !== nothing && m.captures[1] in _POSTGRES_CONTRIB_FIELDS ? String(m.captures[1]) : nothing
end

"""
    _split_array_element(args) -> (element, rest)

Separate an `ArrayField`'s element from its own options (#943). `element` is the element call's
source text — the first POSITIONAL argument, or a `base_field=` keyword, which Django's signature
`ArrayField(base_field, size=None, **kwargs)` equally allows — or `nothing` when the call has neither.
`rest` is every other argument, re-joined for `parse_field_args`. A SECOND positional is Django's
`size` (the signature's second slot) and is re-spelled `size=` — left positional, `parse_field_args`
would drop it without a word, and PormG enforces `size` on every write.

The positional test is "no top-level `=`", never a plain `split` on `=`: the element
`models.CharField(max_length=10)` carries one inside its parentheses, and splitting there is how
`parse_field_args` would have read it as a keyword named `models.CharField(max_length`.
"""
function _split_array_element(args::AbstractString)
  element = nothing
  rest = String[]
  positionals = 0
  for tok in split_field_options(args)
    kv = _split_top_level_assign(tok)
    # `*args` / `**common_kwargs` has no `=` either, but it is not a positional slot: counting it
    # turned `ArrayField(X, **OPTS)` into `size=**OPTS` and aborted the whole import. It stays in
    # `rest`, where `parse_field_args` passes over it exactly as it does on any other field.
    if startswith(tok, '*')
      push!(rest, tok)
      continue
    end
    kv === nothing && (positionals += 1)
    if element === nothing && (kv === nothing || kv[1] == "base_field")
      element = kv === nothing ? tok : kv[2]
    elseif kv === nothing && positionals == 2
      push!(rest, "size=" * tok)
    else
      push!(rest, tok)
    end
  end
  return (element, join(rest, ", "))
end

"""
    _array_element_call(element) -> nothing | (type, args)

Read an `ArrayField` element as a field call — `models.CharField(...)`, a bare `CharField(...)`, or
any dotted target — returning the Django type name and the argument text. `nothing` when it is not a
call at all (a bare name such as `base_field=TAG_FIELD`), which the importer cannot follow.
"""
function _array_element_call(element::AbstractString)
  m = match(_CALL_TARGET_RE, element)
  m === nothing && return nothing
  args = _balanced_group(element)
  args === nothing && return nothing
  return (type = String(m.captures[1]), args = args)
end

# `class_name` and `class_label` are two different jobs and must NOT be collapsed into one (#371):
#
#   - `class_name` is half of the enum SCOPE KEY. `enums` is keyed by `(app_index, bare Python
#     class name)`, so the `enum_scopes` default below has to stay bare — an "app.Class" string in
#     that slot makes every `_lookup_enum` miss and silently drops the choices and defaults of every
#     `TextChoices` in a labelled import, which is precisely what #342 exists to make work. Note the
#     app is ALREADY carried, as the `Int`; spelling it again in the string would double-qualify.
#   - `class_label` is what a `# PormG:` marker and a `@warn` NAME. That has to be app-qualified, or
#     two apps' `Spectator` produce reports the reader cannot tell apart.
#
# They coincide exactly when the import carries no app label, which is why the default is safe.
#
# (`enum_scopes` looks droppable — the sole production caller passes it explicitly, so its default
# is dead on the real path. Leave it: it is the only thing documenting how the map is built, and
# removing it turns this comment into the next reader's silent enum regression.)
#
# #402: `class_content` entries are `(owner, stmt)` and `enum_scopes` is keyed BY that owner, because
# a class's statements do not all come from one module — `_inherited_statements` merges an abstract
# base's body in, and that base may live in another app. Resolving every statement under one list
# made a `core` statement bind names in `shop`. The owner travels with the statement; the scope list
# is looked up per statement from it.
function process_class_fields!(fields_dict::Dict{Symbol, Any},
                               class_content::Vector{Tuple{Tuple{Int, String}, PyStmt}},
                               class_name::AbstractString, is_auth_user::Bool,
                               autofields_ignore::Vector{String}, parameters_ignore::Vector{String},
                               markers::Vector{String} = String[],
                               enums = Dict{Tuple{Int, String}, Dict{String, _PyEnum}}(),
                               enum_scopes::Dict{Tuple{Int, String}, Vector{Tuple{Int, String}}} =
                                 Dict((1, String(class_name)) =>
                                        Tuple{Int, String}[(1, String(class_name)), (1, "")]);
                               class_label::AbstractString = class_name,
                               strict_fields::Bool = false,
                               # Keyword rather than a fourth positional (#512): `enums` and
                               # `enum_scopes` are positionals-with-defaults, and wedging one
                               # between them would silently re-bind every existing call.
                               enum_aliases = Dict{Tuple{Int, String}, Dict{String, _PyEnum}}(),
                               # The `(app, class)` tag `_import_django_apps` puts on THIS class's
                               # own statements. Needed whole, not by name (#429): the
                               # inheritance-cycle guard is keyed on `(app, cls.name)`, so it
                               # refuses a class inheriting from itself in the SAME app and says
                               # nothing about a same-named abstract base in another one —
                               # `core.Spectator` abstract, `archive.Spectator` concrete is an ordinary Django
                               # layout. Comparing the name alone called both owners "this class".
                               own_owner::Tuple{Int, String} = (1, String(class_name)),
                               # #948: every app's `_AppScope`, for bare-name option values. A
                               # keyword for #512's reason; `nothing` resolves no name.
                               consts::Union{Nothing, Vector{_AppScope}} = nothing,
                               # #1041: when given, the surviving "imported as <base>" notes are
                               # handed back here instead of emitted, each with the type of the
                               # field built, so the caller can emit them AFTER
                               # `_resolve_relation_targets!` — which may still drop a ManyToMany or
                               # degrade a ForeignKey to a plain column, and a note pushed before
                               # that would contradict the marker that reports it.
                               subclass_notes::Union{Nothing, OrderedDict{Symbol, Any}} = nothing)
  # Django's `AbstractUser` columns. A Bool rather than the base-list STRING it used to compare
  # against (#341): the base list is now parsed, so `class User(AbstractUser, SomeMixin)` and a
  # class reaching `AbstractUser` through an abstract base both qualify — an equality test on the
  # whole base list matched neither.
  #
  # `id` is deliberately NOT one of them (#369). `AbstractUser` INHERITS Django's implicit `id`
  # from `models.Model` rather than owning it, so a declared `primary_key=True` suppresses it here
  # exactly as on any other model — and the caller already applies that rule to every class it
  # emits. Injecting one here instead claimed the key before a single field had been read, so a
  # legacy user table keyed on `enrolment` came out with TWO primary keys and could never load.
  # Do not re-add it.
  #
  # Returns `(declared_pk, unsupported_pk, unsupported_fields, ignored_fields)`. Each answers a
  # different question the caller has to ask, and none of the four can be derived from `fields_dict`
  # after the fact — which is the whole reason they exist:
  #
  #   - `declared_pk` — keys whose declaration said `primary_key=True` and whose field this function
  #     actually BUILT. The caller reports the ones that did not survive as a built key (`lost_pk`),
  #     with wording that names the reason: a field type PormG cannot make a primary key.
  #   - `unsupported_pk` — the same claim from a field whose TYPE PormG does not implement (#410).
  #     There is no column to report a lost key on, so it is kept OUT of `declared_pk`, whose report
  #     would otherwise name a column the generated file does not contain; the field's own marker
  #     carries the consequence instead. It still suppresses the implicit `id`: a key of an
  #     unimplemented type is a key the Django table HAS, and substituting `id` for it would name a
  #     column that table has not got (#369).
  #   - `unsupported_fields` — EVERY key skipped as an unimplemented type, key or not. This is what
  #     answers "did the class claim this name", which is not the same question as "is there a field
  #     at this key" and must not be approximated by it: `id = models.SmallIntegerField()` claims
  #     `id` and leaves `fields_dict` untouched, so a `haskey` test answered "free" and wrote an
  #     `IDField` over it — the #400 clobber again, one skip path further along, with the field's own
  #     marker already in the file saying that column was not imported.
  #   - `ignored_fields` — EVERY key dropped because its Django type is in `autofields_ignore` (#428).
  #     The same question as `unsupported_fields` asks, reached from the one remaining direction, and
  #     a SEPARATE set because the two have different answers and different remediation: a type PormG
  #     cannot build versus a type the CALLER asked to drop. Deliberately NOT folded into
  #     `unsupported_fields`, whose every report says "PormG does not implement this" — a sentence
  #     that is simply false about `autofields_ignore = ["CharField"]`, and would send the reader
  #     hunting in this repository for a limitation that is their own argument.
  #
  #     It is a key claim ONLY. It must never reach `declared_pk`/`unsupported_pk`: an ignored
  #     `primary_key=True` field contributes no column, so it cannot be the key, and letting it
  #     suppress the implicit `id` is #346 exactly — the model then came out with no fields at all.
  #     What it does claim is the NAME, so the caller does not invent a differently-typed column
  #     under it. Dropping a column and inventing another one under its name are two requests, and
  #     `autofields_ignore` is only the first.
  declared_pk = Set{Symbol}()
  unsupported_pk = Set{Symbol}()
  unsupported_fields = Set{Symbol}()
  ignored_fields = Set{Symbol}()

  # Who last wrote each key, and from which class body (#429). NOT returned — nothing outside this
  # function asks the question, and the report it feeds is emitted here.
  #
  # Two statements can resolve to one key, and the later one wins with no report at all:
  # `owner = models.ForeignKey(Other, …)` writes `:owner_id` under Django's `_id` suffix rule, and
  # `owner_id = models.IntegerField()` writes `:owner_id` too. The relation — its target, its
  # `on_delete`, its `related_name` — is gone, and nothing in the artifact says a ForeignKey was
  # ever declared. Reverse the two lines and the FK wins instead, equally quietly.
  #
  # Last-write-wins is CORRECT and load-bearing: abstract-base merging concatenates ancestors'
  # statements ahead of the child's precisely so a child can override an inherited field. That is
  # the common case and it must stay silent.
  #
  # So the report fires on either of two signals, and it takes BOTH to draw the line in the right
  # place:
  #
  #   * the same OWNER wrote the key twice. `class_content` entries carry the `(app, class)` the
  #     statement was WRITTEN in (#402) — a merged statement keeps its ancestor's, the child's own
  #     body carries the child's — so this is answerable here and was not before.
  #     `_inherited_statements` walks with a `seen` set, so one owner tuple cannot contribute a key
  #     twice through a diamond: same owner means same class body, structurally.
  #   * the two statements use DIFFERENT field names. An override always re-declares the same
  #     attribute (`full_name` over `full_name`); two differently spelled attributes landing on one column is
  #     never an override in any arrangement, because only the `_id` suffix rule can make that
  #     happen. Owner alone missed it across the inheritance boundary:
  #
  #         class Base(models.Model):                       # abstract
  #             other = models.ForeignKey(Other, …)         # column `other_id`
  #         class Thing(Base):
  #             other_id = models.IntegerField()            # column `other_id`
  #
  #     — the relation gone, silently, which is #429's own problem statement one merge hop away.
  #     Django rejects this too: abstract-base fields are COPIED into the child, so they are in
  #     `cls._meta.local_fields`, which is exactly what `_check_column_name_clashes` iterates, and
  #     models.E007 fires. The earlier claim that this shape was legal Django was simply wrong.
  claimed = Dict{Symbol, Tuple{Tuple{Int, String}, String, String, Int, Union{Nothing, String}}}()

  # #1041: the "imported as <base>" note of each custom-field-class statement, keyed by the column it
  # wrote. Held back until the loop ends, because a LATER statement can still replace that column —
  # most often silently, a child re-declaring a field it inherited — and a note pushed on the spot
  # then describes a declaration the file does not contain. Any later statement on the key cancels
  # it; the flush after the loop emits only what survived and was actually built.
  pending_subclass_notes = OrderedDict{Symbol, Tuple{String, String, String, Int, String}}()

  if is_auth_user
      fields_dict[:password] = Models.CharField()
      fields_dict[:last_login] = Models.DateTimeField()
      fields_dict[:is_superuser] = Models.BooleanField()
      fields_dict[:username] = Models.CharField()
      fields_dict[:first_name] = Models.CharField()
      fields_dict[:last_name] = Models.CharField()
      fields_dict[:email] = Models.CharField()
      fields_dict[:is_staff] = Models.BooleanField()
      fields_dict[:is_active] = Models.BooleanField()
      fields_dict[:date_joined] = Models.DateTimeField()
  end

  # Iterate over the fields in the class content. Each entry is a LOGICAL statement (#340), so a
  # field wrapped across physical lines is matched like any other.
  for (stmt_owner, stmt) in class_content
    parsed = _match_field_statement(stmt.text)
    parsed === nothing && continue

    # The scopes THIS statement resolves enum references under — its owner's, not the class's
    # (#402). A statement merged in from an abstract base in another app binds names in that base's
    # module, exactly as Python does.
    #
    # The fallback derives a list from the OWNER, never from `class_name`. It is dead on the
    # production path (`_import_django_apps` precomputes one entry per owner in `class_content`),
    # but "borrow the child's list when the owner is missing" would reintroduce exactly the defect
    # this change removes — quietly, and only for whatever shape made the lookup miss.
    stmt_scopes = get(enum_scopes, stmt_owner) do
      Tuple{Int, String}[(stmt_owner[1], stmt_owner[2]), (stmt_owner[1], "")]
    end

    # The custom field class this statement calls, when it was resolved to a Django type (#1041).
    # `nothing` for every ordinary `models.X(...)` statement.
    custom_type = nothing
    # Its informational marker, pushed only once the column is known to be IMPORTED — after the
    # `autofields_ignore` and #410 skips, either of which would make "imported as X" false.
    subclass_note = nothing
    # A custom field class defined in this import's scope (#1041): `batch_no = BatchField(max_length=50)`
    # over `class BatchField(models.CharField)`. Read as its base, with the call's own options — the
    # base is in the source, and the column type, length, nullability and default are all in the
    # call. Only a BARE target is looked up, as a base token is: a dotted one names a module this
    # file never had, and `_resolve_base` resolves names, not attribute paths.
    #
    # Read off the OWNER's app, not the class's: a statement merged in from an abstract base in
    # another app names classes in that base's module, as Python does (#402).
    field_subclass_refusal = nothing
    #
    # Not gated on `_looks_like_a_field_call`: `salary = Money(max_digits=10, decimal_places=2)` over
    # `class Money(models.DecimalField)` is a field whatever its name, and resolution is already the
    # discriminator — a Manager, an enum or a model class reaches no concrete Django field type, so it
    # resolves to `nothing` and stays as quiet as it was.
    if parsed.type === nothing && consts !== nothing && _field_call_namespace(parsed.args) == ""
      target = String(match(_CALL_TARGET_RE, parsed.args).captures[1])
      sub = _resolve_field_subclass(consts, stmt_owner[1], target)
      sub_args = sub === nothing ? nothing : _balanced_group(parsed.args)
      if sub !== nothing && sub.refusal !== nothing
        field_subclass_refusal = (target, sub)
      elseif sub !== nothing && sub_args !== nothing
        custom_type = target
        spelled = join(sub.chain, "(") * "(" * sub.written * ")"^length(sub.chain)
        subclass_note = (
          "# PormG: field '$(parsed.name)' on '$(class_label)' (models.py line $(stmt.lineno)) " *
          "is $(spelled) — imported as $(sub.base) with the call's own options. Any Python-side " *
          "behaviour of '$(target)' (pre_save, get_prep_value, validators) is not replicated by " *
          "PormG." *
          (sub.init_override ?
             " Its class chain also overrides __init__, which may supply options (max_length, " *
             "default, …) the call does not show — compare this declaration against the column " *
             "before you migrate." : ""),
          sub.base)
        parsed = (name = parsed.name, type = sub.base, args = sub_args)
      end
    end

    if parsed.type === nothing
      # #340's actual requirement: never drop a FIELD in silence. An assignment whose right-hand
      # side is a field-shaped call the importer cannot read (`tags = HStoreField()` — a field
      # imported directly rather than through `models.`) is reported with its source line so the
      # author can declare it by hand. Managers, constants and enum members are not fields and
      # stay quiet: see `_looks_like_a_field_call` for why the test is deliberately narrow.
      #
      # This path claims NO KEY, and deliberately so (#428, explicitly out of its scope). Every other
      # skip in this loop records the key it would have written — `unsupported_fields` for #410,
      # `ignored_fields` for #428 — so the caller's `:id` guard can ask "did the class claim this
      # name". Here it cannot: `parsed.type === nothing` is exactly the case where the type is
      # unknown, and the key is a FUNCTION of the type. `id = HStoreField()` writes column `id`,
      # but `id = TreeForeignKey(...)` writes `id_id` in Django and leaves `id` genuinely free — so
      # claiming on the NAME would suppress an implicit `id` the Django table really does want.
      # Reporting the wrong one of those two is worse than reporting neither, and the field's own
      # marker above already tells the reader the column is missing.
      # A later declaration of this NAME replaces any custom-field column an earlier one wrote, as
      # far as Django is concerned, so that one's "imported as" note no longer describes the file
      # (#1041). Matched on the name because the key of an unreadable call is unknowable (below).
      filter!(kv -> kv.second[2] != parsed.name, pending_subclass_notes)
      # A refused custom field class is a field even when its name does not look like one.
      if _looks_like_a_field_call(parsed.args) || field_subclass_refusal !== nothing
        @warn "import: field-shaped call the importer cannot read; not imported — declare it in PormG by hand" field=parsed.name class=class_label line=stmt.lineno reason=(field_subclass_refusal === nothing ? "" : field_subclass_refusal[2].refusal)
        # ...and a marker in the generated file, not the warning alone (#341). A console warning
        # scrolls away; whoever opens the generated file months later needs to see the gap there.
        #
        # A custom field class that WAS resolved but refused (#1041) says why, so the reader does
        # not go looking for a parsing limitation: its base type is known and is not the column.
        why = field_subclass_refusal === nothing ? "" :
              " '$(field_subclass_refusal[1])' subclasses $(field_subclass_refusal[2].base), but " *
              "$(field_subclass_refusal[2].refusal), so it is not imported as one."
        push!(markers, "# PormG: field '$(parsed.name)' on '$(class_label)' (models.py line " *
                       "$(stmt.lineno)) is a field-shaped call the importer cannot read — NOT " *
                       "imported." * why * " Declare it in PormG by hand; until you do, the column " *
                       "is still in the database and absent from this model, so makemigrations " *
                       "reads it as drift and proposes DROPPING it.")
      end
      continue
    end

    field_name = parsed.name
    # Django's spelling and PormG's are tracked SEPARATELY (#399), because only one of the two jobs
    # wants the mapped name. `django_type` is what the models.py actually wrote, and it is what every
    # path that REPORTS or IGNORES a field must name: `autofields_ignore` is documented in Django's
    # vocabulary (`["Manager"]`), and a marker naming a type the author never typed is #371 all over
    # again. `field_type` — the mapped name — exists for the CONSTRUCTOR lookup and nothing else.
    # They differ only for the names in `DJANGO_AUTO_KEY_TYPES`; for every other type the map is the
    # identity and the two are the same string. `AutoField` is why this separation is not academic:
    # it is a name Django uses for a type PormG deliberately no longer provides (#408), so the two
    # vocabularies have to stay addressable apart.
    django_type = String(parsed.type)
    field_type = django_field_type(django_type)
    field_args_str = parsed.args

    # The key this statement writes, computed up front so the bookkeeping below can name it without
    # restating the ForeignKey `_id` rule.
    #
    # Computed HERE, above the `autofields_ignore` test rather than below it (#428), because that
    # test `continue`s and a statement it drops still CLAIMS this name — see `ignored_fields` in the
    # contract above. It depends on nothing but `field_name` and `field_type`, both settled three
    # lines up, so moving it earlier crosses no dependency.
    field_key = field_type in ["ForeignKey", "OneToOneField"] ? Symbol("$(field_name)_id") :
                                                                Symbol(field_name)
    # This statement writes or claims `field_key`, whatever happens to it below, so an earlier custom
    # field's "imported as" note on that column is no longer true (#1041). The NAME cancels too: a
    # child's `code = models.ForeignKey(…)` replaces an inherited `code = CodeField(…)` in Django
    # although the two write different keys (`code_id` vs `code`).
    delete!(pending_subclass_notes, field_key)
    filter!(kv -> kv.second[2] != field_name, pending_subclass_notes)

    # A Django field type PormG does not implement (#410). DECIDED here, ACTED on below — the two
    # cannot be one statement, and the gap between them is the whole design (#429 moved the decision
    # a few lines earlier still, so the collision report below can say which column actually
    # survives; it is unchanged, and everything the comment requires of it is about what comes
    # AFTER it, not before):
    #
    #   * deciding here mutes the option-level reports for a column that will not exist.
    #     `parse_field_args` says things like "…has no choices slot… The column is unaffected", and
    #     for a skipped field every one of them describes a column that is about to not exist. BOTH
    #     of its channels have to go: the markers into a throwaway vector, and the `@warn`s into a
    #     `NullLogger`. Muting only one leaves the console contradicting the artifact.
    #   * acting below — after `autofields_ignore` and after the primary-key bookkeeping — is what
    #     makes the skip safe. A type the CALLER dropped must not be reported as unimplemented, and a
    #     `primary_key=True` on an unimplemented type has to be SEEN, or the caller substitutes an
    #     `id` for a key the Django table really has (#369's defect, reached from a new direction).
    #
    # The options are still parsed in full rather than scanned for `primary_key` by hand: a second,
    # simpler reader of Django's argument syntax is a second thing to keep in step with the first.
    #
    # `NullLogger` silences EVERY level, `@error` included. That is safe only because every log site
    # reachable from `parse_field_args` is a field-OPTION report on the column being skipped — the
    # helpers below it (`parse_value`, `parse_choices`, `split_field_options`) emit nothing at all. If
    # you ever add an `@error` in there for something structural, exempt it from this scope or it
    # will vanish without trace for exactly the fields already in trouble.
    #
    # An `ArrayField` (#943) is decided by its ELEMENT, on the same "decided here" terms: the element
    # is split off its own options now, so `parse_field_args` below sees only `size=`/`null=`/… and
    # never misreads `models.CharField(max_length=10)` as a keyword. `array_reason` names the element
    # in every report when PormG's `ArrayField` cannot hold it.
    array_element, array_reason = nothing, nothing
    if field_type == "ArrayField"
      element_src, field_args_str = _split_array_element(field_args_str)
      array_element, array_reason = _array_element_support(element_src)
    end
    unsupported_type = !_is_pormg_field_type(field_type) || array_reason !== nothing
    # What a skipped column IS, for the three reports below that name it. Byte-identical to the
    # pre-#943 wording for every non-array type.
    unsupported_what = array_reason !== nothing ? array_reason :
                       custom_type !== nothing ?
                         "a $(custom_type), a subclass of models.$(django_type), which PormG does " *
                         "not implement" :
                       "a models.$(django_type), a field type PormG does not implement"
    # `autofields_ignore` is in the author's vocabulary, and a custom field class is a name the
    # author typed (#1041): either its own name or its Django base drops it.
    is_ignored = django_type in autofields_ignore ||
                 (custom_type !== nothing && custom_type in autofields_ignore)

    # Two statements from ONE class body writing one key (#429). Reported here, before either skip
    # branch acts, so the report does not depend on which half of the pair happened to be buildable:
    # `owner = ForeignKey(…)` colliding with `owner_id = models.IntegerField()`,
    # `owner_id = models.SmallIntegerField()` (#410 skips it) and `owner_id = models.TextField()`
    # under `autofields_ignore` are one defect, and all three deserve to be named.
    #
    # They do NOT all deserve the same sentence about the outcome, and the first draft of this gave
    # them one. The three dispositions of the LATER statement produce three different artifacts, and
    # the ignore case produces the opposite of what "the later one wins" says:
    #
    #   * buildable       — the later statement overwrites the key; the earlier one is gone.
    #   * #410 skip       — that branch `delete!`s the key, so NEITHER column reaches the model.
    #   * autofields_ignore — that branch does not delete, so whatever the EARLIER statement built is
    #                       what stands. Saying "the earlier one is lost, including any relation it
    #                       declared" there points the reader at a ForeignKey that is rendered four
    #                       lines below, and says nothing about the column that actually vanished.
    #
    # So the outcome clause is chosen from the later statement's disposition, both of which are
    # decidable here: `unsupported_type` is a pure function of `field_type` (moved above this block
    # for that reason, still ahead of `parse_field_args` as its own comment requires), and the ignore
    # test is a membership check on `django_type`.
    #
    # The gate is "same class body OR different attribute names" — see `claimed` above for why it
    # takes both to leave a legitimate override silent while catching the cross-body clobber.
    prior = get(claimed, field_key, nothing)
    if prior !== nothing && (prior[1] == stmt_owner || prior[2] != field_name)
      (_, prior_name, prior_type, prior_line, prior_custom) = prior
      # What each declaration's TYPE is called in the report: the class the author typed when it was
      # a custom field class (#1041), never the base the importer read it as. `prior_type` itself
      # stays the Django type, because the ManyToMany test below is about what the field IS.
      prior_shown = something(prior_custom, prior_type)
      this_shown = something(custom_type, django_type)
      prior_call = prior_custom === nothing ? "models.$(prior_type)" : prior_custom
      this_call = custom_type === nothing ? "models.$(django_type)" : custom_type
      later_ignored = is_ignored
      same_body = prior[1] == stmt_owner
      same_name = prior_name == field_name
      # A ManyToManyField takes a NAME but declares no column on this table — its data lives in a
      # through table. So it can collide with a ForeignKey's `_id` key (`other` vs `other_id`) while
      # "both write the column" is false of it, and Django's own column check never compares the two.
      m2m_involved = prior_type == "ManyToManyField" || django_type == "ManyToManyField"

      # WHERE each declaration was written. Neither is necessarily this class: `class_content` merges
      # every abstract ancestor's body ahead of the child's, so a collision can be wholly inherited —
      # from one base, or from two different ones in a multiple-inheritance or grandparent chain.
      # Naming the wrong file is worse than naming none, because the reader opens it and finds
      # neither field. Compared as the whole `(app, class)` tuple — see `own_owner` on the signature
      # for why the class name alone is not enough — and a base from another app says so, because
      # two apps may each declare a class of that name.
      _where(o) = o == own_owner ? "declared on this class" :
                  "inherited from the abstract base '$(o[2])'" *
                    (o[1] == own_owner[1] ? "" : " of another app in this import")
      origin = !same_body ? " (the first $(_where(prior[1])), the second $(_where(stmt_owner)))" :
               stmt_owner == own_owner ? " in the SAME class body" :
               " (both in the body of the abstract base '$(stmt_owner[2])')"

      outcome = later_ignored ?
        "The later declaration is dropped by `autofields_ignore`, so the column below — if this " *
        "class emits one under that name at all — is the EARLIER declaration's, not the one the " *
        "last statement in this body describes. " :
        unsupported_type ?
        "NEITHER reaches the model: the later declaration" *
        (array_reason !== nothing ? " is an ArrayField whose element PormG's ArrayField cannot hold, " :
                                    "'s Django type has no PormG counterpart, ") *
        "and skipping it removes the column both statements name (see the marker below). " :
        "Only the later declaration reaches the model below; the earlier one is lost, including " *
        "any relation it declared. "

      # What DJANGO makes of the same file, which is not one answer. The E007 sentence was printed
      # unconditionally and is false in two of the three shapes:
      #
      #   * same attribute name twice — a class body is a namespace dict, so the second assignment
      #     REBINDS the first and `ModelBase.__new__` receives one attribute. `manage.py check`
      #     passes. Telling that author their project is broken, and to "rename one of the two
      #     fields", is wrong twice over: renaming would create a second column they never wanted.
      #   * a ManyToManyField — `_check_column_name_clashes` iterates `local_fields`, which holds
      #     concrete columns only; an m2m lives in `local_many_to_many` and is never compared.
      #
      # It stays true, and worth saying, for the shape the issue was filed about: two differently
      # named concrete fields landing on one column.
      verdict = same_name ?
        "Python keeps only the last assignment in a class body, so Django sees ONE field here and " *
        "`manage.py check` passes — this is a duplicate declaration in the source rather than a " *
        "schema clash. Delete the declaration you did not mean." :
        m2m_involved ?
        "Django compares column names across concrete fields only, and a ManyToManyField is not " *
        "one, so `manage.py check` may well accept this — rename one of the two fields anyway, or " *
        "the other declaration is lost with nothing in the schema to show for it." :
        "Django rejects this itself (models.E007), so it can only reach here from a models.py that " *
        "never passed `manage.py check` — rename one of the two fields."

      @warn "import: two declarations collide on one name; one of them is lost" class=class_label name=String(field_key) first="$(prior_name) = $(prior_call)()" first_line=prior_line second="$(field_name) = $(this_call)()" second_line=stmt.lineno same_class_body=same_body first_written_in=prior[1][2] second_written_in=stmt_owner[2] later_dropped=(later_ignored ? "autofields_ignore" : array_reason !== nothing ? "unholdable ArrayField element" : unsupported_type ? "unimplemented type" : "")
      push!(markers, "# PormG: '$(class_label)' declares '$(prior_name)' ($(prior_shown), models.py " *
                     "line $(prior_line)) and '$(field_name)' ($(this_shown), line " *
                     "$(stmt.lineno))" * origin * ", and both " *
                     (m2m_involved ? "take the name" : "write the column") * " '$(field_key)'" *
                     # Only worth saying when the `_id` suffix is what made two differently spelled
                     # field names land on one column; for `x` twice over it is noise.
                     (same_name ? ". " : " — Django appends `_id` to a ForeignKey's column name. ") *
                     # Only the first half of this is true in every arrangement. "…and the
                     # column the other declaration would have written goes with it" assumed the
                     # m2m was the SURVIVOR: with the m2m declared first the ForeignKey's column is
                     # rendered four lines below, and with both sides m2m no column was ever in
                     # play. `outcome` already says who survived, so the clause was redundant as
                     # well as false.
                     (m2m_involved ?
                        "A ManyToManyField declares no column on this table — it takes the NAME, " *
                        "and keeps its data in a through table. " : "") *
                     outcome * verdict)
    end
    claimed[field_key] = (stmt_owner, field_name, django_type, stmt.lineno, custom_type)

    # Parse field arguments
    parse_args() = parse_field_args(field_args_str, django_type, parameters_ignore;
                                    enums = enums, enum_aliases = enum_aliases,
                                    class_name = class_name,
                                    enum_scopes = stmt_scopes, class_label = class_label,
                                    field_name = field_name,
                                    markers = unsupported_type ? String[] : markers,
                                    consts = consts, const_owner = stmt_owner, lineno = stmt.lineno)
    options, related_model, resolved_from_name, default_from_db_default =
      unsupported_type ? with_logger(parse_args, NullLogger()) : parse_args()

    # An IGNORED field type contributes no column, so it cannot be the primary key either. Tested
    # BEFORE the primary-key bookkeeping below for that reason (#346): the other order let
    # `autofields_ignore = [… "CharField"]` claim the PK from a `CharField(primary_key=True)` and
    # then drop it, so the synthetic `id` was suppressed and the model came out with NO fields at
    # all. `_import_django_apps` then skipped it silently — while the class index had already handed
    # it a binding, so every ForeignKey to it named a binding the generated file never defined.
    #
    # Matched on `django_type`, NOT the mapped name: the option is documented as "Django field types
    # to ignore", so `autofields_ignore = ["BigAutoField"]` has to mean the name in the models.py.
    # Matching the mapped name would make that entry a silent no-op AND make `["AutoField"]` quietly
    # swallow types the caller never named.
    #
    # The KEY is claimed on the way out (#428). That is not a softening of the rule above — nothing
    # here reaches `declared_pk`, so #346's case is untouched and an ignored `primary_key=True` field
    # still lets the implicit `id` in. What it stops is the other half: `id = models.CharField(…)`
    # dropped by `autofields_ignore = [… "CharField"]` used to leave `:id` looking free to the
    # caller's guard, which then wrote a BIGINT auto key over a VARCHAR column, with no marker
    # anywhere. The caller asked for that column to be dropped; it did not ask for a differently
    # typed one to be invented under its name.
    if is_ignored
      # Last-write-wins, the same rule the trio below applies: this statement overrides whatever an
      # ancestor wrote at this key, so an earlier #410 claim on it is no longer the reason the column
      # is missing and must not be the one reported. Done here rather than by moving those `delete!`s
      # above this branch, so no other path's behaviour shifts. `declared_pk` is deliberately NOT
      # touched — neither direction — because #346 turns on an ignored field never participating in
      # the primary-key bookkeeping at all.
      delete!(unsupported_pk, field_key)
      delete!(unsupported_fields, field_key)
      push!(ignored_fields, field_key)
      continue
    end

    # A narrower Django key came through as the one PormG can round-trip — the key is faithful, the
    # declared width is not. Reported for the same reason every other degrade in this file is:
    # whoever opens the generated file months from now has no other way to learn that the models.py
    # said something narrower. Placed AFTER the ignore check, so a field the caller dropped is not
    # reported as imported.
    if haskey(DJANGO_DEGRADED_FIELD_TYPES, django_type)
      @warn "import: no PormG key type round-trips this Django field type; imported as IDField" class=class_label field=field_name django_type=django_type django_width=DJANGO_AUTO_KEY_TYPES[django_type]
      push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' is a Django " *
                     "$(django_type) ($(DJANGO_AUTO_KEY_TYPES[django_type])) — imported as " *
                     "$(field_type) (BIGINT). " * DJANGO_DEGRADED_FIELD_TYPES[django_type])
    end

    # Whether DJANGO called this field the primary key — recorded beside the built field because it
    # cannot be read back off it (#369). Most PormG field types do not accept `primary_key` at all:
    # `_drop_unaccepted_django_options!` drops it before the constructor refuses it (#1333), so a
    # legacy table keyed on `ref_code = models.IntegerField(primary_key=True)` yields a field that
    # denies being the key. Deciding the implicit `id` from the built fields ALONE would then invent
    # an `id` column the Django table has not got. Mirrors `fields_dict`'s last-write-wins, so a
    # child overriding an inherited key with a plain field drops the claim along with the value.
    #
    # A ManyToManyField is excluded outright: it contributes no column, `sManyToManyField` hardcodes
    # `primary_key = false`, and Django rejects the combination anyway — so recording one would
    # report a lost column that never was a column.
    if field_type != "ManyToManyField" && get(options, :primary_key, false) == true
      push!(declared_pk, field_key)
    else
      delete!(declared_pk, field_key)
    end
    # The same last-write-wins, for #410's sets: a child overriding an inherited field of an
    # unimplemented type with one this importer CAN build drops the old claim along with it. Both are
    # re-added a few lines below if this statement is itself unimplemented.
    delete!(unsupported_pk, field_key)
    delete!(unsupported_fields, field_key)
    # And for #428's set, for the same reason: a child overriding a field its base declared with an
    # ignored type drops the ignore claim along with it. Unreachable from the ignore branch above —
    # that one `continue`s before this line — so the claim only ever clears when a later statement
    # actually gets this far.
    delete!(ignored_fields, field_key)

    # #410: a field type PormG does not implement. Skip the COLUMN, not the file. Before this, one
    # `models.GenericIPAddressField` (mapped since #28) aborted `_import_django_apps` outright and every model in every
    # app of the call was lost — the same blast radius #268, #342 and #399 each closed for one
    # specific CAUSE, walked back into by the next unmapped type. Degrading is the general fix;
    # mapping names one at a time is a treadmill.
    #
    # `strict_fields` mirrors `strict_relations` for the caller who would rather fail the import than
    # receive a model with a column missing — the two failure modes are not ranked, they are a choice
    # (a missing column reads as drift to `makemigrations`, and that is not always the cheaper one).
    if unsupported_type
      strict_fields && throw(InvalidMigrationError(
        "import: field '$(field_name)' in class '$(class_label)' (models.py line $(stmt.lineno)) is " *
        "$(unsupported_what), and strict_fields = true. " *
        "Declare that column by hand, add \"$(something(custom_type, django_type))\" to " *
        "autofields_ignore to drop it " *
        "deliberately" *
        # `autofields_ignore` matches the Django TYPE, so for an array it drops every ArrayField in
        # the import — the holdable ones too. Say so rather than hand out a broader cut than asked.
        (array_reason !== nothing ? " (which drops EVERY ArrayField in this import, not just this one)" : "") *
        ", or set strict_fields = false to import the model without it."))
      # The declaration WINS over whatever sits at this key, exactly as a buildable one would.
      # `class_content` merges abstract bases by concatenation and lets the last write win, so an
      # inherited `ref_code = CharField(primary_key=True)` overridden by an unimplemented type used to
      # leave the BASE's field standing — the model rendered a VARCHAR(10) primary key over a
      # SMALLINT column while the marker beside it said that column was not imported. A skip that
      # does not delete is not a skip; it is a silent fallback to the wrong type.
      #
      # The reach is per-KEY, not per-declaration, so it also crosses statements: `owner_id =
      # models.SmallIntegerField()` removes the column an earlier `owner = models.ForeignKey(...)`
      # built, because both write `:owner_id`. That is deliberate — it is precisely what a BUILDABLE
      # `owner_id = models.IntegerField()` already does — and Django rejects the pair itself
      # (models.E007, a column-name clash), so no valid project can reach it. The alternative,
      # leaving the FK standing, is worse: the marker would then claim a column that is right there.
      delete!(fields_dict, field_key)
      push!(unsupported_fields, field_key)

      # A DECLARED key of a type that never became a column. Moved out of `declared_pk` so the
      # caller's `lost_pk` report — which names a column it says was "imported WITHOUT" its key —
      # does not describe a column the generated file has not got; the marker below carries the
      # consequence instead. It still suppresses the implicit `id`: see the note on the sets above.
      declared_key = field_key in declared_pk
      if declared_key
        delete!(declared_pk, field_key)
        push!(unsupported_pk, field_key)
      end
      if array_reason === nothing
        @warn "import: field type PormG does not implement; the column is NOT imported" class=class_label field=field_name django_type=django_type line=stmt.lineno primary_key=declared_key
      else
        @warn "import: an ArrayField element PormG's ArrayField cannot hold; the column is NOT imported" class=class_label field=field_name reason=array_reason line=stmt.lineno primary_key=declared_key
      end
      push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' (models.py line " *
                     "$(stmt.lineno)) is $(unsupported_what) — NOT imported. Declare it by hand; " *
                     "until you do, the column is " *
                     "still in the database and absent from this model, so makemigrations reads " *
                     "it as drift and proposes DROPPING it." *
                     (declared_key ?
                        " It is also this model's PRIMARY KEY in Django, so the model below has " *
                        "NO key. No `id` was substituted, because Django's table has no such " *
                        "column — but that leaves the model unusable by anything that needs a " *
                        "key: a ManyToManyField pointing at it makes the WHOLE generated file " *
                        "fail to load, and a ForeignKey pointing at it loads and is silently " *
                        "wrong." : "") *
                     " Pass strict_fields = true to fail the import instead of skipping a column.")
      continue
    end

    # The column survived both skips, so "imported as X" is now true (#1041).
    if subclass_note !== nothing
      pending_subclass_notes[field_key] =
        (subclass_note[1], field_name, String(custom_type), stmt.lineno, subclass_note[2])
    end

    # #420. `related_name` is the one option whose value has to survive as a lookup-path SEGMENT, and
    # until now nothing validated its shape anywhere. Checked here rather than left to the field
    # constructor because the constructor sees only the value — this site also knows the Python class
    # and attribute it came from, which is the difference between a grep and a line number on a
    # project with hundreds of models.
    #
    # Aborting the import is the right severity, not a harsh one: `related_name='a__b'` is invalid
    # Django as well — system check `fields.E309`, "Reverse query name '%s' must not contain '__'" —
    # so no project that passes `manage.py check` can reach this branch. That is why it does not go
    # through the recover-and-continue path the `choices`/`default` disagreement below uses.
    if haskey(options, :related_name) && options[:related_name] isa AbstractString &&
       Models._illegal_accessor_name(String(options[:related_name]))
      throw(InvalidMigrationError(
        "Error processing field '$field_name' in class '$class_label': " *
        "related_name=\"$(options[:related_name])\" cannot contain \e[1m__\e[0m or \e[1m@\e[0m, " *
        "nor end with \e[1m_\e[0m. " *
        "$(Models._accessor_illegality_reason(String(options[:related_name]))) Django refuses the " *
        # Name the check that actually fired: E309 is "must not contain", E308 is "must not end
        # with an underscore". Citing both would name one that did not apply, in the same message
        # whose reason clause branches precisely to avoid that.
        "same name — system check \e[1m" *
        (occursin(r"__|@", String(options[:related_name])) ? "fields.E309" : "fields.E308") *
        "\e[0m — so `manage.py check` would not have accepted this model either."))
    end

    # An `ArrayField`'s element (#943), read like any other field — its own `max_length`,
    # `max_digits`, `decimal_places`, `null`, enum-resolved `choices` — and reported under this
    # column's name. Parsed HERE, after both skip branches, so a column `autofields_ignore` dropped or
    # #410 skipped never reports on its element.
    element_type, element_options = nothing, nothing
    element_resolved = Tuple{String, String}[]
    element_default_from_db_default = false
    if array_element !== nothing
      element_type = django_field_type(array_element.type)
      element_options, _, element_resolved, element_default_from_db_default =
        parse_field_args(array_element.args, array_element.type, parameters_ignore;
                                            enums = enums, enum_aliases = enum_aliases,
                                            class_name = class_name, enum_scopes = stmt_scopes,
                                            class_label = class_label, field_name = field_name,
                                            markers = markers,
                                            consts = consts, const_owner = stmt_owner,
                                            lineno = stmt.lineno)
      _drop_array_element_column_kwargs!(element_options, field_name, class_label, array_element.type, markers;
                                         default_from_db_default = element_default_from_db_default)
      _drop_unaccepted_django_options!(element_options, element_type, field_name, class_label, markers;
                                       element_of = field_type)
    end
    _drop_unaccepted_django_options!(options, field_type, field_name, class_label, markers)

    # One constructor for the first attempt AND the #342 retry below, so a new field shape gets one
    # home rather than two arms kept in step by hand. `field_key` already carries the "_id" suffix
    # foreign keys take.
    construct(opts, eopts = element_options) =
      field_type in ("ForeignKey", "OneToOneField") ? getfield(Models, Symbol(field_type))(related_model; opts...) :
      field_type == "ManyToManyField" ? Models.ManyToManyField(related_model; opts...) :
      field_type == "ArrayField" ? Models.ArrayField(getfield(Models, Symbol(element_type))(; eopts...); opts...) :
      getfield(Models, Symbol(field_type))(; opts...)

    # Instantiate the field
    try
      field_type in ("ForeignKey", "OneToOneField") && _normalize_django_set_default!(options, field_name, class_label)
      fields_dict[field_key] = construct(options)
    catch e
      @pormg_debug
      # #342's safety net. A choices/default disagreement is the ONE construction failure that used
      # to abort the entire import — every other model in the file lost to one enum. Retry once
      # without those two kwargs; the column survives, its enumeration does not, and the generated
      # file says so.
      #
      # Not redundant with the drop rules in `parse_field_args`: this catches the case where both
      # kwargs resolve perfectly well and the PAIR is invalid — `choices=Status.choices` with a
      # `default` that is not one of the members.
      #
      # The retry SUCCEEDING is the whole safety property, and no inspection of the error is needed
      # to get it. Removing exactly these two kwargs changes nothing else, so a construction that
      # starts working without them failed because of them; one that still fails falls through to
      # the normal path untouched. An unsupported field TYPE (#268) no longer reaches this block at
      # all: #410 skips it before the `try`, so `getfield(Models, …)` here can no longer raise
      # `UndefVarError`. What still lands here is a type PormG HAS whose arguments it refuses —
      # `DecimalField(primary_key=True)` is the standing example, and it rethrows below.
      #
      # The `haskey` test below is an OPTIMIZATION, not a guard: with neither kwarg present the
      # filter removes nothing and the retry would simply repeat the same failing call. Do not read
      # it as load-bearing — `recovered` is what makes this safe.
      if haskey(options, :choices) || haskey(options, :default)
        retry_options = filter(kv -> !(kv.first in (:choices, :default)), options)
        recovered = try
          fields_dict[field_key] = construct(retry_options)
          true
        catch e2
          # A control-flow exception is not a field-validation failure and must not be swallowed
          # into `recovered = false` (#322's lesson: an interrupt in the wrong place leaves state
          # nobody can reason about).
          (e2 isa InterruptException || e2 isa StackOverflowError) && rethrow()
          false
        end
        if recovered
          reason = _reason_text(sprint(showerror, e))
          # Name only what was actually there. The blanket "choices and default … the enumeration
          # is not enforced" claimed an enumeration on fields that had none — an over-long `default`
          # on a plain CharField recovers through this same path.
          dropped = join(("`$(_django_option_name(k, default_from_db_default))`"
                          for k in (:choices, :default) if haskey(options, k)), " and ")
          tail = haskey(options, :choices) ? " The column is real; the enumeration is not enforced." :
                                             " The column is real, but its default is now unset here" *
                                             " while Django still declares one."
          @warn "import: field option rejected; field imported without it" class=class_label field=field_name dropped=dropped reason=reason
          push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' — $(dropped) rejected " *
                         "and dropped: $(rstrip(reason, '.')).$(tail)")
          continue
        end
      end
      # #948's stage, after #342's and only when an option came from a constant: a constant can
      # resolve perfectly well to a value the constructor refuses (`MAX_LEN = "ten"`, `size=-1`).
      # Retry without every constant-sourced option — the element's included — and, when #342's
      # stage ran, without `choices`/`default` too, since that stage alone did not recover. #342's
      # stage runs FIRST and unchanged, so a field whose constants are fine keeps them.
      if !isempty(resolved_from_name) || !isempty(element_resolved)
        from_constants = Set{Symbol}(Symbol(k) for (k, _) in resolved_from_name)
        element_cleared = Set{Symbol}(Symbol(k) for (k, _) in element_resolved)
        # The constant-sourced options alone first, so a valid inline `choices` survives a refused
        # `max_length=BAD`; `choices`/`default` join them only when that is not enough.
        attempts = [from_constants]
        (haskey(options, :choices) || haskey(options, :default)) &&
          push!(attempts, union(from_constants, Set([:choices, :default])))
        cleared = nothing
        for attempt in attempts
          ok = try
            fields_dict[field_key] =
              construct(filter(kv -> !(kv.first in attempt), options),
                        element_options === nothing ? nothing :
                          filter(kv -> !(kv.first in element_cleared), element_options))
            true
          catch e2
            (e2 isa InterruptException || e2 isa StackOverflowError) && rethrow()
            false
          end
          ok && (cleared = attempt; break)
        end
        recovered = cleared !== nothing
        if recovered
          reason = _reason_text(sprint(showerror, e))
          dropped = join(vcat(["`$(_django_option_name(k, default_from_db_default))` (from `$(n)`)"
                               for (k, n) in resolved_from_name],
                              ["the element's `$(_django_option_name(k, element_default_from_db_default))` (from `$(n)`)"
                               for (k, n) in element_resolved],
                              ["`$(_django_option_name(k, default_from_db_default))`" for k in (:choices, :default)
                               if k in cleared && haskey(options, k) && !(k in from_constants)]),
                         ", ")
          @warn "import: field option rejected; field imported without it" class=class_label field=field_name dropped=dropped reason=reason
          push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' — $(dropped) rejected " *
                         "and dropped: $(rstrip(reason, '.')). The column is real; check the " *
                         "constant's value.")
          continue
        end
      end
      # A FieldValidationError/InvalidValueError from field construction is already the right
      # type — stringifying it into an ErrorException would eject it from the taxonomy (audit).
      # It is re-raised as the SAME type with the field and class in front (#948): the bare
      # constructor message named neither, which on a project with hundreds of models left the
      # reader grepping for a value.
      ctx = "Error processing field '$field_name' in class '$class_label': "
      e isa FieldValidationError && throw(FieldValidationError(ctx * e.msg))
      e isa InvalidValueError && throw(InvalidValueError(ctx * e.msg))
      e isa PormGError && rethrow()
      throw(InvalidMigrationError(ctx * "$(e)"))
    end
  end

  # The custom-field notes no later statement overrode (#1041). `haskey` is belt and braces: every
  # path past the deferral builds the column or throws.
  for (key, n) in pending_subclass_notes
    haskey(fields_dict, key) || continue
    if subclass_notes === nothing
      _emit_subclass_note!(markers, class_label, n)
    else
      subclass_notes[key] = (n, typeof(fields_dict[key]))
    end
  end

  return (declared_pk = declared_pk, unsupported_pk = unsupported_pk,
          unsupported_fields = unsupported_fields, ignored_fields = ignored_fields)

end

# Django's auto-increment key types → the PormG constructor to call. ALL of them resolve to
# `IDField`, and the reason is not "closest match" — it is that `IDField` is the ONLY integer key
# type an imported model can be given without condemning it to a migration that never converges:
#
#   * `introspection.jl` force-converts every non-UUID primary key it reads to `IDField` (the
#     `elseif primary_key` branch — deliberate, see #334), so `IDField` is what the database will
#     ALWAYS appear to hold, whatever the column's real width;
#   * a model declaring anything else therefore never equals what introspection reports, and
#     `makemigrations` proposes the same ALTER on that column on every single run, forever.
#
# Still true after #507, for a different reason. The canonical column IR compares a key column
# properly instead of refusing to (`Dialect.describes_same_column` used to return `false` outright
# whenever either side declared a key), but `IDField` and a plain integer field do not compile alike:
# `IDField` carries `unique = true` and a `ColumnIdentity`, an `sBigIntegerField` carries neither. So
# the churn this table avoids is avoided the same way — declare what the reader will report.
#
# `AutoField` (#399) was the counter-intuitive entry while PormG still HAD a field by that name:
# mapping the Django type onto it looked obvious and was wrong, because `sAutoField` was not a fixed
# point of the introspection above. #408 retired that type outright — `Models.AutoField()` now
# raises — so the temptation is gone and this is simply the only mapping available. The synthetic
# `id` this file injects has always used `IDField` for the same reason; these mappings just stop a
# DECLARED key from being treated worse than an undeclared one.
#
# `BigAutoField` and `SmallAutoField` had no PormG counterpart at all, and
# `getfield(Models, :BigAutoField)` used to abort the import of the WHOLE file — every other model
# in it lost to one column.
const DJANGO_AUTO_KEY_TYPES = Dict{String, String}(
  "AutoField"      => "INTEGER",   # Django: serial
  "BigAutoField"   => "BIGINT",    # Django: bigserial — 3.2+'s DEFAULT_AUTO_FIELD, an exact match
  "SmallAutoField" => "SMALLINT",  # Django: smallserial
)

# The subset whose substitution actually LOSES something a reader of the generated file would
# otherwise never learn. `BigAutoField` is absent on purpose: BIGINT auto-increment is precisely
# what `IDField` is, so reporting it would be noise, and a marker emitted for everything is a
# marker that means nothing.
const DJANGO_DEGRADED_FIELD_TYPES = Dict{String, String}(
  dj => "PormG has no $(width) auto-increment key it can round-trip: introspection reports EVERY " *
        "integer primary key as IDField, so any narrower type here would leave makemigrations " *
        "proposing the same ALTER on this column on every run. Your EXISTING column is not " *
        "re-typed; but a table PormG CREATES from this model gets BIGINT, not $(width)."
  for (dj, width) in DJANGO_AUTO_KEY_TYPES if width != "BIGINT"
)

function django_field_type(field_type::AbstractString)::String
  haskey(DJANGO_AUTO_KEY_TYPES, field_type) && return "IDField"
  return String(field_type)
end

"""
    _is_pormg_field_type(t) -> Bool

True when `t` — a type name ALREADY mapped through [`django_field_type`](@ref) — is one this importer
can hand to `getfield(Models, …)` and call.

Both halves are load-bearing, and neither is a stand-in for the other:

  * `isdefined` is the real question. `getfield(Models, :FilePathField)` is the `UndefVarError`
    that used to abort the import of the whole project (#410), and Django ships plenty of types PormG
    has no counterpart for — `SmallIntegerField`, `PositiveBigIntegerField`, `FilePathField`,
    `GeneratedField`. (`GenericIPAddressField` was the #410 example until #28 implemented it.)
  * the suffix test stops a `models.X(...)` call that is NOT a column from being constructed merely
    because `Models` happens to define the same name. `models.UniqueConstraint(...)` and
    `models.Index(...)` are the live examples: both resolve in `Models`, neither is a field, and both
    are legal Python outside a `Meta` block. Reusing `_FIELD_NAME_SUFFIXES` keeps that judgement in
    ONE place — it is the same "does this name a column" test `_looks_like_a_field_call` applies.

Deliberately NOT a check that the constructed value `isa PormGField`: finding that out means calling
the constructor, which is the throw this exists to avoid.

`ArrayField` passes both halves and is then decided by its ELEMENT (#943) — see
[`_array_element_support`](@ref). #28 kept it on the skip path through a third half, a list of types
`Models` defines but the importer could not construct; reading the element emptied that list.
"""
_is_pormg_field_type(t::AbstractString)::Bool =
  any(sfx -> endswith(t, sfx), _FIELD_NAME_SUFFIXES) && isdefined(Models, Symbol(t))

"""
    _array_element_support(element) -> (call, nothing) | (nothing, reason)

Whether PormG's `ArrayField` can hold the element an `ArrayField(...)` declares (#943). `element` is
[`_split_array_element`](@ref)'s source text. On success `call` is the element's `(type, args)`; on
failure `reason` completes "field 'tags' … is …" in every report, naming the element, because
"a field type PormG does not implement" is false of `ArrayField` itself.

The element is refused when it is missing or not a call; when its type is not one this importer can
build at all ([`_is_pormg_field_type`](@ref)); and otherwise when `Models.array_element_kind` has no
method for it — the same table `Models.ArrayField` refuses from, read by DISPATCH so no element is
constructed here, for the reason `_is_pormg_field_type` gives. That one table is also what refuses a
relation and a nested `ArrayField` (one dimension only); no second list restates it.
"""
function _array_element_support(element::Union{AbstractString, Nothing})
  element === nothing &&
    return (nothing, "an ArrayField with no element field the importer can find")
  call = _array_element_call(element)
  call === nothing &&
    return (nothing, "an ArrayField whose element `$(_one_line(element))` is not a field call the " *
                     "importer can read")
  t = django_field_type(call.type)
  holdable = _is_pormg_field_type(t) && _array_element_kind_defined(t)
  holdable && return (call, nothing)
  return (nothing, "an ArrayField of `$(_one_line(element))`, an element PormG's ArrayField cannot hold")
end

# True when `Models.array_element_kind` has a method for `t`'s struct (`CharField` → `sCharField`)
# other than the `::PormGField` fallback that answers `nothing`.
function _array_element_kind_defined(t::AbstractString)::Bool
  s = Symbol("s", t)
  isdefined(Models, s) || return false
  T = getfield(Models, s)
  (T isa Type && T <: Models.PormGField) || return false
  return which(Models.array_element_kind, Tuple{T}) !== which(Models.array_element_kind, Tuple{Models.PormGField})
end

# The keywords Django accepts on an `ArrayField` element and ignores there — `unique`, `db_index`,
# `default`, … describe a COLUMN, and the element is not one (#943). PormG's `ArrayField` refuses them
# rather than ignore them (`Models.ARRAY_ELEMENT_COLUMN_KWARGS`), so passing them through would fail
# the column over something Django never acted on. Dropped, and said so: the declaration still reads
# as if it meant something.
function _drop_array_element_column_kwargs!(element_options::Dict{Symbol, Any}, field_name, class_label,
                                            element_type, markers::Vector{String};
                                            default_from_db_default::Bool = false)
  dropped = [k for k in Models.ARRAY_ELEMENT_COLUMN_KWARGS if haskey(element_options, k)]
  isempty(dropped) && return element_options
  foreach(k -> delete!(element_options, k), dropped)
  names = join(("`$(_django_option_name(k, default_from_db_default))`" for k in dropped), ", ")
  @warn "import: an ArrayField element declares a column option, which Django ignores there; dropped" class=class_label field=field_name element=element_type options=dropped
  push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' is an ArrayField whose " *
                 "$(element_type) element declares $(names) — a column option, which Django " *
                 "ignores on an element and PormG refuses there. Dropped; the column is unaffected.")
  return element_options
end

# #1333: a PormG field constructor refuses a keyword it does not accept, where it used to warn and
# drop it — so the Django options with no counterpart on the PormG field are dropped HERE, where the
# class and field are known, instead of aborting the whole import. Only the ones the constructor
# would refuse: a schema-neutral one (`choices` on a TextField is reported by its own branch,
# `editable` on a ManyToManyField) still reaches the constructor's own warning, as before.
# `primary_key` is dropped without a marker of its own, since `declared_pk`/`lost_pk` already
# report a key PormG cannot keep.
function _drop_unaccepted_django_options!(options::Dict{Symbol, Any}, field_type::AbstractString,
                                          field_name, class_label, markers::Vector{String};
                                          element_of::Union{Nothing, AbstractString} = nothing)
  # A type PormG has no constructor for never gets here (#410 skips it first); a guard, not a branch.
  (haskey(Models._FIELD_KWARG_SPECS, Symbol(field_type)) || field_type == "ManyToManyField") || return options
  accepted = Models._accepted_field_kwargs(field_type)
  dropped = sort!([k for k in keys(options)
                   if !(k in accepted) && !(k in Models._SCHEMA_NEUTRAL_FIELD_KWARGS)])
  isempty(dropped) && return options
  foreach(k -> delete!(options, k), dropped)
  reported = filter(!=(:primary_key), dropped)
  isempty(reported) && return options
  names = join(("`$(k)`" for k in reported), ", ")
  where = element_of === nothing ? "declares" : "declares, on its ArrayField element,"
  @warn "import: a Django option the PormG field does not take; dropped" class=class_label field=field_name field_type=field_type options=reported
  check = field_type == "ManyToManyField" ? "Check the join table against Django's" :
                                             "Check the column against Django's"
  push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' $(where) $(names), which " *
                 "PormG's $(field_type) does not take — dropped. $(check): the option may have " *
                 "changed it there.")
  return options
end

# `class_name` seeds `enum_scopes` — the key vector into `enums`, which is keyed by `(app_index,
# BARE Python class name)` — so it must not be app-qualified; the app is already the `Int`.
# `class_label` only NAMES the class in a report and must be. See the note on
# `process_class_fields!` for why collapsing them silently kills enum resolution (#371, #342). On
# the production path the seeding is moot: the sole caller passes `enum_scopes` explicitly, so
# `class_name` reaches nothing but that default here.
#
# `class_label` is declared AFTER `enum_scopes` deliberately: a keyword default may reference only
# keywords listed before it, and putting `class_label = class_name` above `class_name` compiles
# cleanly and throws `UndefVarError(:class_name)` at call time — on the default path only. Keeping
# it last also leaves the `class_name` → `enum_scopes` coupling visually adjacent.
function parse_field_args(args_str::AbstractString, field_type::AbstractString, parameters_ignore::Vector{String};
                         enums = Dict{Tuple{Int, String}, Dict{String, _PyEnum}}(),
                         enum_aliases = Dict{Tuple{Int, String}, Dict{String, _PyEnum}}(),
                         class_name::AbstractString = "",
                         enum_scopes::Vector{Tuple{Int, String}} = Tuple{Int, String}[(1, String(class_name)), (1, "")],
                         class_label::AbstractString = class_name,
                         field_name::AbstractString = "",
                         markers::Vector{String} = String[],
                         # #948: where a bare-name option value is looked up. `consts` is the
                         # import's `graph.scopes`, `const_owner` the `(app, class)` the statement
                         # was WRITTEN in (#402), and `lineno` its line — a name bound after it is a
                         # `NameError` in Python. With no `consts`, no name resolves.
                         consts::Union{Nothing, Vector{_AppScope}} = nothing,
                         const_owner::Tuple{Int, String} = (1, String(class_name)),
                         lineno::Int = typemax(Int))
  # This function parses field arguments handling nested parentheses and commas
  # and returns the options, the related model, the options whose value came from a constant, and
  # whether `default` was imported from Django's `db_default` (#1469).
  options = Dict{Symbol, Any}()
  # `(option, constant)` for every option whose value was read through a constant (#948). Returned so
  # a construction failure can drop exactly these and say which constant it came from.
  resolved_from_name = Tuple{String, String}[]
  options_list = split_field_options(args_str)
  # println(options_list)
  related_model = missing
  # Enum references this file cannot resolve (`from .enums import Status`), as (option, enum) pairs.
  # Each one is dropped where it is found — the literal must never reach the field constructor,
  # since `default="Status.DRAFT"` against an empty `choices` is exactly the FieldValidationError
  # that aborted the whole import. This list only drives the REPORT, so one field yields one marker
  # naming every option it lost and why.
  unresolved_enums = Tuple{String, String}[]
  through_fields_read = false          # #1198: pins taken from `through_fields`, checked after the loop
  django_db_default = nothing          # #1469: the raw `db_default`, translated after the loop
  django_default_text = ""             # #1469: `default=` as written, for the marker that drops it
  for option_str in options_list
      key_value = split(option_str, "=", limit=2)
      if length(key_value) == 2
          key = strip(key_value[1])
          value = strip(key_value[2])
          key == "default" && (django_default_text = _one_line(value))
          field_type == "ManyToManyField" && key == "blank" && continue
          key in parameters_ignore && continue
          # Django's `through_fields = ("team", "driver")` names the through model's key to each end,
          # the owner's first (#1198): PormG's `source_field` / `target_field`, which take the
          # through model's field KEY, and a ForeignKey's key here is `<name>_id`. Left to
          # `parse_value` it read as a `choices` list of no pairs and was lost, so a through model
          # with two keys to one end could not be loaded. `_pin_through_join_keys!` checks the pins
          # against the through model once it is built.
          if field_type == "ManyToManyField" && key == "through_fields"
              ends = _parse_through_fields(value)
              if ends === nothing
                  @warn "import: through_fields is not two quoted field names; dropped" class=class_label field=field_name
                  push!(markers, "# PormG: through_fields on '$(class_label).$(field_name)' is not two " *
                                 "quoted field names, so it is dropped and PormG infers the through " *
                                 "model's keys instead.")
              else
                  options[:source_field] = string(ends[1], "_id")
                  options[:target_field] = string(ends[2], "_id")
                  through_fields_read = true
              end
              continue
          end
          # Django callable datetime defaults (e.g. default=timezone.now) have no
          # literal equivalent in PormG. Map them to auto_now_add, which sets the
          # column to the current timestamp on creation — the closest semantics.
          if key == "default" && field_type in DATETIME_FIELD_TYPES && is_current_time_default(value)
              options[:auto_now_add] = true
              continue
          end
          # Django's `default=list` on an `ArrayField` (#943) — a callable returning a fresh empty
          # list — is PormG's empty-vector default, stored as the literal `{}`. Left to `parse_value`
          # it became the text `"[]"`, which is not an array literal, and the default was rejected.
          if key == "default" && field_type == "ArrayField" && value in ("list", "list()", "[]")
              options[:default] = Any[]
              continue
          end
          # A bare name (#948): `max_length=MAX_LEN`, `choices=STATUS_CHOICES`, `size=MAX_TAGS`.
          # `parse_value` handed it through as the text "MAX_LEN", which a typed constructor refuses —
          # and that refusal aborted the import of every model in every app of the call. A constant
          # this file binds to a literal is read; anything else is dropped and reported, never kept
          # as text, because `db_column="COL"` or `default="uuid4"` in the schema is a silent wrong
          # value rather than a missing one.
          if _is_bare_py_name(value) && !(key in _SYMBOL_VALUED_OPTIONS) &&
             !(key == "default" && value in ("list", "dict"))
              c = consts === nothing ? nothing : _resolve_py_constant(consts, const_owner, value, lineno)
              takes_container = key == "choices" || (key == "default" && field_type == "ArrayField")
              if c === nothing || (c.container && !takes_container) || (!c.container && key == "choices")
                  why = c === nothing ? "a name the importer cannot resolve to a literal" :
                        c.container   ? "a name bound to a tuple or list, which `$(key)` cannot take" :
                                        "a name bound to a single value, which `choices` cannot take"
                  @warn "import: option value is a name the importer cannot resolve to a literal; dropped" class=class_label field=field_name option=key name=value
                  push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' has " *
                                 "`$(key)=$(value)`, $(why) — `$(key)` was dropped. Only a constant " *
                                 "assigned a literal above this line in the same models.py (at " *
                                 "module level or in the class body) is read; a callable, an " *
                                 "import or a constant from another module is not.")
                  continue
              end
              push!(resolved_from_name, (String(key), String(value)))
              value = c.text
          end
          # A tuple or list default on an ArrayField (#948): `default=["SOFT"]` is the array {SOFT}.
          # Left to `parse_value`, a list became the text `["SOFT"]`, which the constructor refused,
          # and a tuple went through `parse_choices` and came out as an EMPTY default, silently.
          if key == "default" && field_type == "ArrayField" && (inner = _py_paren_scalar(value)) !== nothing
              value = inner
          end
          if key == "default" && field_type == "ArrayField" && _is_py_container(value)
              items = _py_literal_items(value)
              if items === nothing
                  @warn "import: ArrayField default is not a list of literals; dropped" class=class_label field=field_name value=_one_line(value)
                  push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' has " *
                                 "`default=$(_one_line(value))`, which is not a list of literals " *
                                 "the importer can read — `default` was dropped.")
              else
                  options[:default] = items
              end
              continue
          end
          # Resolve `Status.choices` / `Status.DRAFT` BEFORE parse_value (#342), which would
          # otherwise hand the literal text through and let CharField reject the pair.
          resolved = _resolve_enum_reference(value, enums, enum_aliases, enum_scopes, class_label, field_name, key, markers, unresolved_enums)
          # Django's `db_default` (#1469) is held back, not stored: Django wraps a non-expression in
          # `Value()`, so `db_default="x"` is the TEXT x, while PormG's slot reads a String as SQL.
          # Only the raw source can tell the string `"Now()"` from the call `Now()`, so the text (or
          # the enum member's value) is kept and translated after the loop, once `default` is known.
          if key == "db_default"
            resolved === _ENUM_DROP && continue
            django_db_default = resolved === _ENUM_NOT_A_REFERENCE ? String(value) : Some(resolved)
            continue
          end
          # A DISTINCT sentinel, not `nothing`: `parse_value("None")` is `nothing`, so an enum
          # member declared `VOID = None, "Void"` resolved to `nothing` and was read here as
          # "dropped" — the option vanished with no warn and no marker, which is the one thing this
          # importer promises never to do.
          resolved === _ENUM_DROP && continue       # dropped, and already reported
          if resolved !== _ENUM_NOT_A_REFERENCE
            options[Symbol(key)] = resolved
          elseif key == "choices"
            # Routed explicitly rather than through `parse_value`, whose bracket branch only takes
            # `(...)`. A `[...]` container fell through to a raw String and was re-parsed much later
            # by `Models.parse_choices`, which still keeps the quote characters — so one generated
            # model carried both spellings, the very thing the normalization exists to prevent.
            bad = String[]
            kept_verbatim = String[]
            parsed = parse_choices(value, bad, kept_verbatim)
            for k in kept_verbatim
              # A SEPARATE message from the `skipped` loop below, and that separation is the point
              # (#501). This entry was not dropped — it is in the generated `choices` tuple, holding
              # the source text of an expression Python would have computed. Saying "not a
              # (value, label) pair" about it would be a true sentence about a different defect,
              # which is why #497 filed this rather than reusing that channel.
              @warn "import: a choices entry is not one literal; kept as source text" class=class_label field=field_name entry=_one_line(k)
              push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' has a choices " *
                             "entry the importer cannot read as literals — kept as the source " *
                             "text, not the value it denotes: $(_one_line(k))")
            end
            for b in bad
              # Two shapes share this channel and a reader must be able to tell them apart: the
              # WHOLE option was unreadable (a bare name, nothing parsed), or ONE entry inside a
              # readable container was malformed and its siblings survived.
              whole = isempty(parsed) && length(bad) == 1 && b == _one_line(value)
              @warn "import: choices could not be read; dropped" class=class_label field=field_name entry=_one_line(b) whole_option=whole
              push!(markers, whole ?
                "# PormG: field '$(field_name)' on '$(class_label)' has `choices=$(_one_line(b))`, " *
                "which is a name rather than a literal — the whole option was dropped." :
                "# PormG: field '$(field_name)' on '$(class_label)' has a choices entry that is not " *
                "a (value, label) pair — that entry was dropped: $(_one_line(b))")
            end
            # Nothing readable means the option is DROPPED, not set to `()`. An empty tuple declares
            # an enumeration with no members, which is a stranger claim than declaring none — and it
            # round-trips into the generated file as a literal `choices=()`.
            isempty(parsed) || (options[Symbol(key)] = parsed)
          else
            # A `default` written as a string but not readable as ONE literal — `default='a' + 'b'`,
            # the adjacent-literal `default='it''s'`, an f-string, a raw or bytes literal, a
            # triple-quoted one — has a value this importer cannot compute (#497). It is kept
            # verbatim, exactly as a dotted `default=uuid.uuid4` is above, and reported for the same
            # reason: source text landing in the schema as a literal default is not something to
            # discover later.
            #
            # Emitted HERE and not inside `parse_value`, which has no class, field or marker list —
            # and which runs under a `NullLogger` with a throwaway `markers` vector for an
            # unimplemented field type, where a warning would vanish (see `process_class_fields!`).
            #
            # Only `default`, matching the dotted-default rule above: `related_name` and friends are
            # not schema, and a quoted-looking one is caught by its own validator. A TYPED field
            # (Integer, FK, Boolean, Date) will additionally report the constructor rejection below —
            # the same double-report `default=uuid.uuid4` already produces. `CharField` with no
            # `choices` and `TextField` accept any string, so for those two this is the only report
            # that will ever be made, which is what makes it necessary rather than decorative.
            #
            # A `choices` ENTRY travels `parse_choices`/`_strip_py_quotes` instead and is reported on
            # its own channel, in the `key == "choices"` branch above (#501). It used to earn no
            # marker at all, because the only channel available said "not a (value, label) pair",
            # which states the wrong reason; #497 filed that rather than bending the message.
            if key == "default" && _py_opens_string(value) && !_py_quoted_literal(value)
              @warn "import: default is not one readable string literal; kept verbatim" class=class_label field=field_name value=_one_line(value)
              push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' has " *
                             "`default=$(_one_line(value))`, which the importer cannot read as one " *
                             "string literal — kept verbatim as text. The stored default is that " *
                             "source text, not the value it denotes.")
            elseif key == "default" && field_type == "DecimalField" &&
                   (decimal_text = _py_decimal_call_text(value)) !== nothing
              # #1967: `Decimal('0.00')` is a call whose value is known. Its text is the default, read by the
              # constructor through the same decimal reader, so a value the column cannot hold (`decimal_places`,
              # `max_digits`) is refused there and dropped with #342's warning and marker, like any refused default.
              options[:default] = decimal_text
              continue
            elseif key == "default" && _py_looks_like_call(value)
              # A CALL (#501). `default=uuid.uuid4` — the bare name — is reported above by
              # `_resolve_enum_reference`'s dotted branch; add the parentheses and that branch stops
              # matching, while the branch above never starts, so the call was the one shape both
              # reports missed. `elseif` and not a second `if`: the two are mutually exclusive by
              # construction (a value cannot both open with a quote and start with a name), and
              # chaining them keeps it that way if either predicate is ever widened.
              #
              # `default=timezone.now()` on a date/time field never reaches here — it is mapped to
              # `auto_now_add` and `continue`d far above. On any other field type it does, and
              # should: there is no current-timestamp default to give a CharField.
              @warn "import: default is a call the importer cannot evaluate; kept verbatim" class=class_label field=field_name value=_one_line(value)
              push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' has " *
                             "`default=$(_one_line(value))`, a call the importer cannot evaluate — " *
                             "kept verbatim as text. The stored default is that source text, not " *
                             "the value the call returns.")
            end
            n = isempty(resolved_from_name) || last(resolved_from_name)[1] != key ? nothing : _py_number(value)
            options[Symbol(key)] = n === nothing ? parse_value(value) : n
          end
      else
        if field_type in ["ForeignKey", "OneToOneField", "ManyToManyField"]
          related_model = replace(key_value[1], "\"" => "", "'" => "") |> string
          field_type in ["ForeignKey", "OneToOneField"] && (options[:pk_field] = "id")
        end
      end
  end

  # One marker per FIELD, not per option: a `choices=X.choices, default=X.MEMBER` pair naming the
  # same unknown enum is one problem, and saying it twice is noise. The options themselves were
  # already dropped at the point each was read.
  #
  # Deliberately NOT a blanket "drop both": if `choices` resolves and only `default` does not, the
  # field keeps its enumeration and loses just the default. Discarding the resolvable half would
  # throw away information the source actually gave us.
  if !isempty(unresolved_enums)
    names = join(("`$(e)`" for e in unique(last.(unresolved_enums))), ", ")
    opts = join(("`$(k)`" for k in unique(first.(unresolved_enums))), " and ")
    # "does not define", not "enum": the same shape catches a module constant
    # (`default=constants.MAX_QTY`), and calling that an enumeration in the artifact is a lie the
    # reader has no way to check.
    @warn "import: name is not defined in this file; option dropped" class=class_label field=field_name reference=unique(last.(unresolved_enums)) options=unique(first.(unresolved_enums))
    push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' references $(names), which " *
                   "this file does not define — $(opts) dropped. The column is real. If that is an " *
                   "enumeration, import the module defining it alongside this one, or declare the " *
                   "choices by hand.")
  end

  # `choices` only exists on CharField. Every other field type would take it to `_common_kwargs`,
  # which warns anonymously ("Unexpected parameter for TextField", a schema-neutral keyword, #1333)
  # and drops it — true but useless for finding the field. Report it here, where the field, class
  # and value are all known.
  if haskey(options, :choices) && field_type != "CharField"
    delete!(options, :choices)
    @warn "import: this field type has no choices slot; the option was dropped" class=class_label field=field_name field_type=field_type
    push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' declares choices, but " *
                   "$(field_type) has no choices slot in PormG (only CharField does) — dropped. " *
                   "The column is unaffected.")
  end

  # `through_fields` names keys of a through model; without `through=` there is none, and pinning
  # its names would address auto join-table columns Django never created (Django refuses the field
  # too: fields.E337). Decided after the loop because `through=` may come after it (#1198).
  if through_fields_read && !haskey(options, :through)
    delete!(options, :source_field)
    delete!(options, :target_field)
    @warn "import: through_fields without through=; dropped" class=class_label field=field_name
    push!(markers, "# PormG: through_fields on '$(class_label).$(field_name)' has no through model " *
                   "to name keys on (Django refuses it too: fields.E337), so it is dropped.")
  end

  # After the loop because `default=` may come after `db_default=` in the source (#1469).
  default_from_db_default = false
  if django_db_default !== nothing
    had_default = haskey(options, :default)
    landed = _translate_django_db_default!(options, django_db_default, field_type, field_name,
                                           class_label, markers, django_default_text)
    # #948's retry filters and names options by the constant they were read through, so that record
    # follows the translation: a replaced `default` is gone, and a `db_default` read through a
    # constant is now the option it landed in.
    default_replaced = landed == "default" || (had_default && !haskey(options, :default))
    filter!(p -> !(p[1] == "default" && default_replaced), resolved_from_name)
    for (i, (k, n)) in pairs(resolved_from_name)
      k == "db_default" && (resolved_from_name[i] = (something(landed, ""), n))
    end
    filter!(p -> !isempty(p[1]), resolved_from_name)
    default_from_db_default = landed == "default"
  end

  # The fourth value says the `default` in `options` is Django's `db_default` (#1469), so a later
  # report names the option the reader will find in their models.py.
  return options, related_model, resolved_from_name, default_from_db_default
end

# The Django keyword a PormG option came from: `default` is `db_default` when it was imported from one.
_django_option_name(k, default_from_db_default::Bool)::String =
  Symbol(k) === :default && default_from_db_default ? "db_default" : String(Symbol(k))

# Django's `Now()` under every import spelling of it.
const _DJANGO_NOW_RE = r"^(?:(?:django\.db\.)?models\.(?:functions\.)?|functions\.)?Now\(\s*\)$"
# Django's `Value(<x>)` (#1469), what a non-expression `db_default` means: the capture is the argument
# list, which may carry an `output_field=` beside the value.
const _DJANGO_VALUE_RE = r"^(?:(?:django\.db\.)?models\.(?:expressions\.)?|expressions\.)?Value\((.*)\)$"s

# The literal a Django `db_default` source text denotes, wrapped in `Some` (`Some(nothing)` for
# `None`), or `nothing` when the text is an expression rather than a literal.
function _django_db_default_literal(text::AbstractString)::Union{Some, Nothing}
  t = strip(text)
  m = match(_DJANGO_VALUE_RE, t)
  if m !== nothing
    # `Value(value, output_field=None)`: the second argument, by keyword or by position, types the
    # value and does not change it.
    args = filter(!isempty, strip.(_py_split_top(m.captures[1], ',')))
    (isempty(args) || length(args) > 2) && return nothing
    t = args[1]
  end
  _is_py_literal(t) || return nothing
  # The value `default=<same text>` imports as, so the two spellings generate the same line; an
  # integer is read through `_py_number` so `-1` and `1_000` are numbers, as Django stores them. A
  # float stays text, which a `DecimalField` reads without a binary round trip.
  n = _py_number(t)
  return Some(n isa Int ? n : parse_value(t))
end

# Two `default` values that denote the same thing, however each was spelled: `0` read as an `Int`
# by one path and as the text "0" by `parse_value` on the other.
_same_django_default(a, b)::Bool =
  isequal(a, b) || (!(a isa Bool) && !(b isa Bool) &&
                    (n = _py_number(string(a)); n !== nothing && isequal(n, _py_number(string(b)))))

"""
    _translate_django_db_default!(options, raw, field_type, field_name, class_label, markers) -> Union{String, Nothing}

Translate a Django `db_default` (#1469) into what PormG declares for the same column, and return the
option it landed in (`"default"`, `"db_default"`) or `nothing` when it was not imported. `raw` is the
source text, or `Some(value)` for an enum member already resolved to its value.

Django's `db_default` takes a literal (wrapped in `Value()`) or an expression; PormG's slot takes only
an expression, and a literal belongs in `default=` (#1033), which renders the same `DEFAULT` clause.
So a literal becomes `default`, `Now()` becomes the portable `CURRENT_TIMESTAMP` (`CURRENT_DATE` on a
`DateField`), and any other expression is dropped with a marker rather than aborting the import. A
Django string is never handed to `db_default`: it is data there, and SQL here.

When Django also declares a different `default`, the `db_default` wins and the `default` is dropped
with a marker. PormG takes one default per column, and Django's `default` is Python-side only, while
its `db_default` is the column the database holds — the one PormG's migrations compare against.
"""
function _translate_django_db_default!(options::Dict{Symbol, Any}, raw::Union{String, Some},
                                       field_type::AbstractString, field_name::AbstractString,
                                       class_label::AbstractString, markers::Vector{String},
                                       default_text::AbstractString = "")::Union{String, Nothing}
  text = raw isa Some ? nothing : String(strip(raw))
  literal = raw isa Some ? raw : _django_db_default_literal(text)
  # The markers quote both options as the source spells them, so the reader can grep for them.
  spelled = raw isa Some ? _py_spelling(something(raw)) : _one_line(text)
  default_spelled = isempty(default_text) ? _py_spelling(get(options, :default, nothing)) : default_text
  if literal !== nothing
    value = something(literal)
    if haskey(options, :default) && !_same_django_default(options[:default], value)
      _report_dropped_django_default!(markers, field_name, class_label, default_spelled,
                                      "db_default=$(spelled)", value === nothing)
      delete!(options, :default)
    end
    value === nothing && return nothing       # `None`: DEFAULT NULL is no default at all
    options[:default] = value
    return "default"
  end
  if occursin(_DJANGO_NOW_RE, text) && field_type in ("DateTimeField", "DateField")
    if haskey(options, :default)
      _report_dropped_django_default!(markers, field_name, class_label, default_spelled,
                                      "db_default=$(spelled)", false)
      delete!(options, :default)
    end
    options[:db_default] = field_type == "DateField" ? "CURRENT_DATE" : "CURRENT_TIMESTAMP"
    return "db_default"
  end
  @warn "import: db_default is neither one literal nor Now(); not imported" class=class_label field=field_name value=_one_line(text)
  push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' has " *
                 "`db_default=$(_one_line(text))`, which is neither one literal the importer can read " *
                 "nor `Now()` on a date or datetime field — not imported. If it is a value, declare " *
                 "it by hand as `default = …`; if it is SQL, pin it per engine: " *
                 "`db_default = (postgres = \"…\",)`.")
  return nothing
end

function _report_dropped_django_default!(markers::Vector{String}, field_name::AbstractString,
                                         class_label::AbstractString, default_spelled::AbstractString,
                                         db_default_spelled::AbstractString, none_wins::Bool)
  @warn "import: Django declares both default and db_default; the default was dropped" class=class_label field=field_name
  outcome = none_wins ?
    "`db_default=None` declares no database default, and it wins: `default` was dropped, so the " *
    "column has no default. Django applies its `default` only in Python, so rows PormG writes get NULL." :
    "PormG takes one default, so `db_default` was kept and `default` dropped. Django applies its " *
    "`default` only in Python, so rows PormG writes get the database's value."
  push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' declares both " *
                 "`default=$(default_spelled)` and `$(db_default_spelled)`; $(outcome)")
  return nothing
end

# A value the importer read, spelled back as the Python literal the reader wrote: `None`, `True`,
# `0`, `"Finished"`. The marker quotes the source, so a Julia spelling (`nothing`) would not grep.
_py_spelling(v)::String =
  v === nothing ? "None" : v isa Bool ? (v ? "True" : "False") :
  v isa Number ? string(v) : _one_line(repr(string(v)))

# Option values that are SYMBOLS by design, not constants: `on_delete=CASCADE` (imported from
# `django.db.models`), and a relation's `to=`/`through=` model name. A bare name there is the
# value, so #948's constant reader leaves it alone.
const _SYMBOL_VALUED_OPTIONS = ("on_delete", "to", "through")

_is_bare_py_name(v::AbstractString)::Bool =
  Base.isidentifier(v) && !(v in ("True", "False", "None"))

# The text inside `t`'s outer brackets when the bracket `t` opens with closes on its LAST character;
# `nothing` otherwise. `(("a", "A"),) + (("b", "B"),)` opens and closes with brackets too, but the
# first group closes early, and reading it as one container kept only that group (#948 review).
function _py_bracket_body(t::AbstractString)::Union{String, Nothing}
  (startswith(t, '(') || startswith(t, '[')) || return nothing
  st = _PyScan()
  i = firstindex(t)
  while i <= lastindex(t)
    j = _py_step!(st, t, i)
    if st.depth == 0 && !_in_string(st)
      j > lastindex(t) || return nothing
      return String(t[nextind(t, firstindex(t)):prevind(t, i)])
    end
    i = j
  end
  return nothing
end

# `("SOFT")` is the string "SOFT", not a tuple: a parenthesised value with no top-level comma. Returns
# that value's text, or `nothing`.
function _py_paren_scalar(v::AbstractString)::Union{String, Nothing}
  t = strip(v)
  startswith(t, '(') || return nothing
  inner = _py_bracket_body(t)
  (inner === nothing || isempty(strip(inner))) && return nothing
  length(_py_split_top(inner, ',')) == 1 || return nothing
  return String(strip(inner))
end

# A tuple or list display: brackets spanning the whole text, not a parenthesised scalar, and not a
# comprehension — `[(x, x.upper()) for x in ("a", "b")]` is bracketed too, and reading its body as
# entries imported the choice `("x", "x.upper()")` (#948 review).
function _is_py_container(v::AbstractString)::Bool
  body = _py_bracket_body(strip(v))
  (body === nothing || _py_paren_scalar(v) !== nothing) && return false
  return !occursin(r"(?:^|\s)for\s", _py_top_level_text(body))
end

# `body` with everything inside a string or a nested bracket blanked to spaces — the text a top-level
# keyword search must look at, so a `for` inside a string or a nested call does not count.
function _py_top_level_text(body::AbstractString)::String
  st = _PyScan()
  buf = IOBuffer()
  i = firstindex(body)
  while i <= lastindex(body)
    top = st.depth == 0 && !_in_string(st)
    j = _py_step!(st, body, i)
    print(buf, top && st.depth == 0 && !_in_string(st) ? body[i:prevind(body, j)] : " ")
    i = j
  end
  return String(take!(buf))
end

# The scalar literals of a `(...)`/`[...]` literal as a Vector, or `nothing` when any entry is not
# one. `None` is an element NULL.
function _py_literal_items(v::AbstractString)
  items = Any[]
  for e in split_field_options(_py_bracket_body(strip(v)))
    x = strip(e)
    isempty(x) && continue
    _is_py_literal(x) || return nothing
    n = _py_number(x)
    push!(items, n === nothing ? parse_value(x) : n)
  end
  return items
end

"""
    _resolve_py_constant(scopes, owner, name, lineno) -> nothing | (text, container)

What a bare `name` written at `lineno` in a statement owned by `owner = (app, class)` holds, when
this models.py binds it to something the importer can read (#948). `text` is the right-hand side's
source: a scalar literal, or a tuple/list literal when `container` is true. `nothing` means no
readable binding.

Python's rule for a name in a class body: the class's own namespace, then the MODULE's. A base
class's namespace is not consulted, and neither is an enclosing scope. `owner` is the statement's
own `(app, class)` (#402), so a statement merged in from an abstract base reads the base's module.

The binding taken is the LAST one before `lineno`: a name bound only after the class is a
`NameError` when Python runs the class body, and a later non-literal rebinding shadows an earlier
literal. A right-hand side that is itself a bare name is followed, under the same rule, from the
line it was written on.

Imported names are never followed (decided for #948). A constant usually lives in `constants.py` or
`settings`, which is not part of the import, so the import binding is recorded and reads as
unresolved.
"""
function _resolve_py_constant(scopes::Vector{_AppScope}, owner::Tuple{Int, String},
                              name::AbstractString, lineno::Int,
                              seen::Set{Tuple{String, Int}} = Set{Tuple{String, Int}}())
  (String(name), lineno) in seen && return nothing
  push!(seen, (String(name), lineno))
  (1 <= owner[1] <= length(scopes)) || return nothing
  tables = scopes[owner[1]].consts
  for scope in (isempty(owner[2]) ? ("",) : (owner[2], ""))
    table = get(tables, scope, Dict{String, Vector{Tuple{Int, String}}}())
    bindings = get(table, String(name), Tuple{Int, String}[])
    idx = findlast(b -> b[1] < lineno, bindings)
    at = idx === nothing ? 0 : bindings[idx][1]
    # A star import between that binding (or the top of the scope) and the use may have rebound it.
    any(b -> at < b[1] < lineno, get(table, "*", Tuple{Int, String}[])) && return nothing
    idx === nothing && continue
    rhs = strip(bindings[idx][2])
    # `(10)` is the number 10 and `(MAX_LEN)` is MAX_LEN: a parenthesised scalar is its value.
    while (inner = _py_paren_scalar(rhs)) !== nothing
      rhs = inner
    end
    _is_py_literal(rhs) && return (text = String(rhs), container = false)
    # A class-body name is followed from the class's scope; a module name only from the module.
    _is_bare_py_name(rhs) &&
      return _resolve_py_constant(scopes, (owner[1], scope), rhs, at, seen)
    _is_py_container(rhs) && return (text = String(rhs), container = true)
    return nothing
  end
  return nothing
end

# Sentinels. Two distinct ones, because `nothing` is a legitimate RESOLVED value: an enum member
# declared `VOID = None, "Void"` parses to `nothing`, and conflating that with "drop" made the
# option disappear with no warn and no marker.
const _ENUM_NOT_A_REFERENCE = :_enum_not_a_reference   # not a reference — parse it normally
const _ENUM_DROP = :_enum_drop                         # drop this option; already reported

# A dotted reference whose head could name an enum: `Status.choices`, `Status.DRAFT`,
# `ImportBatch.Status.DRAFT`. Anything with a call, a bracket or a quote is not one.
const _ENUM_REF_RE = r"^([A-Za-z_][\w.]*)\.([A-Za-z_]\w*)$"

# Django enum attributes that are not a single value and have no PormG equivalent.
const _ENUM_PLURAL_ATTRS = ("values", "labels", "names")

# The attribute shapes worth claiming as an enumeration when the head is NOT a name this file
# defines. `.choices` and its plural siblings are unambiguous, and a member of a Python `Enum` is
# conventionally SHOUTY_CASE.
#
# Without this test, EVERY dotted `default=` was captured: `default=uuid.uuid4`,
# `default=timezone.now` and `default=datetime.date.today` were all dropped and reported as
# enumerations — an undocumented behavior change on fields that have nothing to do with enums, with
# a diagnostic that named the wrong thing.
_looks_like_enum_attr(attr::AbstractString)::Bool =
  attr == "choices" || attr in _ENUM_PLURAL_ATTRS || attr in _ENUM_MEMBER_ATTRS ||
  occursin(r"^[A-Z][A-Z0-9_]*$", attr)

# Single-value attributes OF A MEMBER: `Status.NEW.value`, `.label`, `.name`. Django's own
# `TextChoices` exposes all three, and `.value` is an ordinary way to spell a default.
const _ENUM_MEMBER_ATTRS = ("value", "label", "name")

"""
    _resolve_enum_reference(value, enums, enum_aliases, enum_scopes, class_label, field_name, key, markers, unresolved) -> Any

Resolve a Django enum reference in a field option.

`enum_scopes` does the LOOKUP — it is the ordered list of keys into `enums`, which is keyed by
`(app_index, bare Python class name)`. `class_label` only NAMES the owning class in a report and is
app-qualified (#371); it never reaches a lookup, so the two must not be swapped.

Returns the resolved value, `_ENUM_NOT_A_REFERENCE` when `value` is not one, or `_ENUM_DROP` to mean
"drop this option" (already warned and marked).
"""
function _resolve_enum_reference(value::AbstractString, enums, enum_aliases,
                                 enum_scopes::Vector{Tuple{Int, String}},
                                 class_label::AbstractString,
                                 field_name::AbstractString, key::AbstractString,
                                 markers::Vector{String},
                                 unresolved::Vector{Tuple{String, String}})
  m = match(_ENUM_REF_RE, strip(value))
  m === nothing && return _ENUM_NOT_A_REFERENCE
  head = String(m.captures[1])
  attr = String(m.captures[2])

  # `Status.NEW.value` — a single-value attribute OF A MEMBER. Peel it so the rest of this
  # function sees the member reference it already knows how to resolve. `.label` and `.name` have
  # no PormG equivalent as a column default, so they are reported like the plural attributes.
  if attr in _ENUM_MEMBER_ATTRS
    inner = findlast('.', head)
    if inner !== nothing
      enum_ref = head[firstindex(head):prevind(head, inner)]
      member = head[nextind(head, inner):end]
      if _lookup_enum(enums, enum_aliases, enum_scopes, enum_ref) !== nothing
        if attr != "value"
          @warn "import: enum member attribute has no PormG equivalent; the option was dropped" class=class_label field=field_name attribute="$(head).$(attr)"
          push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' uses " *
                         "`$(head).$(attr)`, which is the member's $(attr) rather than its stored " *
                         "value — PormG has no equivalent, so `$(key)` was dropped.")
          return _ENUM_DROP
        end
        head = String(enum_ref)
        attr = String(member)
      end
    end
  end

  enum = _lookup_enum(enums, enum_aliases, enum_scopes, head)

  if enum === nothing
    # Only `choices`/`default` can carry an enum, and only an enum-SHAPED attribute is worth
    # DROPPING — `on_delete=models.CASCADE` and `default=timezone.now` must keep flowing to
    # `parse_value` exactly as before.
    (key == "choices" || key == "default") || return _ENUM_NOT_A_REFERENCE
    if !_looks_like_enum_attr(attr)
      # Kept verbatim, as before this change — but REPORTED. `default=External.active` is an enum
      # member spelled unconventionally, and it is indistinguishable from `default=uuid.uuid4` by
      # syntax alone. Guessing either way is wrong for the other, so the value is left untouched
      # and the reader is told a dotted expression landed in the schema as a literal.
      key == "default" || return _ENUM_NOT_A_REFERENCE
      @warn "import: dotted default kept verbatim; the importer cannot evaluate it" class=class_label field=field_name value=_one_line(value)
      push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' has " *
                     "`default=$(_one_line(value))`, an expression the importer cannot evaluate — " *
                     "kept verbatim as text. Check it: if it names an enum member or a constant, " *
                     "the stored default is the expression, not its value.")
      return _ENUM_NOT_A_REFERENCE
    end
    push!(unresolved, (String(key), head))
    return _ENUM_DROP
  end

  if attr == "choices"
    bad = [n for (n, v, _) in enum.members if !_is_py_literal(v)]
    if !isempty(bad)
      # `CAR = auto()` is a documented Django idiom, and importing it verbatim gives every member
      # the value "auto()" — duplicates that then PASS validation, because the default is literally
      # in the set. Wrong metadata kept in silence is the mirror of a silent drop.
      @warn "import: enum has members whose values are not literals; choices dropped" class=class_label field=field_name enum=head members=bad
      push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' uses `$(head).choices`, but " *
                     "$(join(("`$(head).$(b)`" for b in bad), ", ")) " *
                     "$(length(bad) == 1 ? "has a value" : "have values") the importer cannot read " *
                     "(a call or an expression, not a literal) — `$(key)` was dropped.")
      return _ENUM_DROP
    end
    if isempty(enum.members)
      @warn "import: enum declares no members; choices dropped" class=class_label field=field_name enum=head
      push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' uses `$(head).choices`, " *
                     "but `$(head)` declares no members — `$(key)` was dropped.")
      return _ENUM_DROP
    end
    return Tuple((_py_scalar_text(v), l) for (_, v, l) in enum.members)
  elseif attr in _ENUM_PLURAL_ATTRS
    @warn "import: enum attribute has no PormG equivalent; the option was dropped" class=class_label field=field_name attribute="$(head).$(attr)"
    push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' uses `$(head).$(attr)`, " *
                   "which is a list of $(attr) rather than (value, label) pairs — PormG has no " *
                   "equivalent, so `$(key)` was dropped.")
    return _ENUM_DROP
  end

  idx = findfirst(t -> t[1] == attr, enum.members)
  if idx === nothing
    @warn "import: enum has no such member; the option was dropped" class=class_label field=field_name reference="$(head).$(attr)"
    push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' references " *
                   "`$(head).$(attr)`, which is not a member of `$(head)` — `$(key)` was dropped.")
    return _ENUM_DROP
  end
  member_value = enum.members[idx][2]
  if !_is_py_literal(member_value)
    @warn "import: enum member value is not a literal; the option was dropped" class=class_label field=field_name reference="$(head).$(attr)" value=_one_line(member_value)
    push!(markers, "# PormG: field '$(field_name)' on '$(class_label)' references " *
                   "`$(head).$(attr)`, whose value is `$(_one_line(member_value))` — a call or an " *
                   "expression the importer cannot read, not a literal. `$(key)` was dropped.")
    return _ENUM_DROP
  end
  # The member's VALUE, canonicalized the same way the `choices` tuple is — otherwise a `1_000`
  # default and a `"1_000"` choice agree with each other and with nothing in the database.
  # `parse_value` handles the non-numeric literals (quoted strings, `None`, booleans).
  n = _py_number(member_value)
  return n === nothing ? parse_value(member_value) : n
end

# Django field types that map to PormG date/time fields carrying auto_now_add.
const DATETIME_FIELD_TYPES = ["DateTimeField", "DateField", "TimeField"]

# Django callables that resolve to "the current moment" at row creation. Used as
# field defaults (e.g. default=timezone.now); they have no literal value to import.
const CURRENT_TIME_CALLABLES = Set([
  "timezone.now",
  "django.utils.timezone.now",
  "datetime.now",
  "datetime.datetime.now",
  "now",
])

function is_current_time_default(value::AbstractString)::Bool
  # Accept both `timezone.now` (callable reference) and `timezone.now()` (call).
  normalized = replace(strip(value), r"\(\s*\)$" => "")
  return normalized in CURRENT_TIME_CALLABLES
end

"""
    _normalize_django_set_default!(options, field_name, class_label) -> options

Rewrite Django's `on_delete=SET_DEFAULT, default=None` on a nullable FK to `SET_NULL` (#287).

Django accepts that combination and it denotes exactly one thing: on parent delete, set the
dependent FK to `None`, i.e. SQL `NULL`. PormG cannot express "SET_DEFAULT whose default is NULL" —
since #287 that pair is a rejected self-contradiction — so the faithful translation is `SET_NULL`.

Without this the importer emits a model file that raises `ModelDefinitionError` the moment it is
loaded through `@import_models`, and regenerating produces the identical unloadable file. Only the
nullable case is rewritten: `SET_DEFAULT` with no default on a **non**-nullable FK is genuinely
contradictory in both ORMs and is left to fail loudly at registration.
"""
function _normalize_django_set_default!(options::Dict, field_name, class_label::AbstractString)
  haskey(options, :on_delete) || return options
  # A malformed on_delete (e.g. Django's `SET(callable)`) throws here; let the field constructor
  # raise it in its usual place rather than from this helper.
  mode = try
    Models._get_on_delete_mode(options[:on_delete])
  catch
    # swallows a malformed on_delete: the field constructor raises it in its usual place (above).
    return options
  end
  mode === Models.SET_DEFAULT || return options
  get(options, :default, nothing) === nothing || return options
  get(options, :null, false) === true || return options

  # Structured, and NAMING the class app-qualified like every other report (#371). It used to
  # carry the field name alone interpolated into the message — the one diagnostic in this file a
  # reader of a multi-app import could not attribute to a model.
  @warn "import: on_delete=SET_DEFAULT with default=None denotes SET NULL; importing it as on_delete=SET_NULL" class=class_label field=field_name
  options[:on_delete] = "SET_NULL"
  return options
end

function parse_value(value::AbstractString)
  value = strip(value)
  if value == "True"
      return true
  elseif value == "False"
      return false
  elseif value == "None"
      # Python's None literal (e.g. default=None) is a null value; map it to
      # Julia's `nothing`. Passing "None" verbatim would crash typed converters
      # such as ForeignKey's default (parse(Int64, "None")).
      return nothing
  elseif value == "list"
      return "[]"
  elseif value == "dict"
      return "{}"
  elseif occursin(r"^\d+$", value)
      return parse(Int, value)
  elseif _py_quoted_literal(value)
      # ONE quoted literal, unquoted UTF-8-safely with its escapes decoded (#497). The test this
      # replaces was `startswith(value, "'") && endswith(value, "'")`, which is equally true of a
      # CONCATENATION — so `default='a' + 'b'` was unquoted to the mangled `a' + 'b` and stored as a
      # literal default. A value that is not one literal now falls through to the verbatim branch
      # below, where `parse_field_args` reports it rather than passing off an expression as a string.
      return _py_unquote(value)
  elseif startswith(value, "(") && endswith(value, ")")
      # Handle nested tuples (e.g., choices)
      return parse_choices(value)
  else
      return String(value)  # Return as string or handle other types as needed
  end
end

"""
    _strip_py_quotes(s) -> String

Strip one layer of matching Python quotes, if present, and decode the literal's escapes.
`"UP"` -> `UP`; `UP` -> `UP`; `'it\\'s'` -> `it's`.

Not folded into `parse_value`: this is for text that is already known to be a bare literal, where
`parse_value`'s type inference (`True`, `None`, integers, nested tuples) would be wrong.

Shares `_py_quoted_literal` with `parse_value` since #497. It was UTF-8 safe already, but it tested
the quotes with `startswith`/`endswith` — true of a concatenation as well as of a literal — so
`choices=[('a' + 'b', 'Label')]` stored the mangled `a' + 'b` as a choice value. Its other three
callers are pre-gated by [`_is_py_literal`](@ref) and could never reach that; `parse_choices` was
not. A non-literal now keeps its quotes, which is still not the value Python would compute, but is
visibly the source text rather than a plausible-looking string.
"""
function _strip_py_quotes(s::AbstractString)::String
  t = strip(s)
  return _py_quoted_literal(t) ? _py_unquote(t) : String(t)
end

# `through_fields = ("team", "driver")` (or a list) → `("team", "driver")`; `nothing` unless the value
# is exactly two quoted Python identifiers (#1198). A name built at runtime is not a pin to guess at.
function _parse_through_fields(value::AbstractString)::Union{Nothing, Tuple{String, String}}
  t = strip(value)
  ((startswith(t, "(") && endswith(t, ")")) || (startswith(t, "[") && endswith(t, "]"))) || return nothing
  inner = t[nextind(t, firstindex(t)):prevind(t, lastindex(t))]
  parts = filter(!isempty, [strip(p) for p in split_field_options(inner)])
  length(parts) == 2 || return nothing
  all(_py_quoted_literal, parts) || return nothing
  names = map(_py_unquote, parts)
  all(Base.isidentifier, names) || return nothing
  return (String(names[1]), String(names[2]))
end

"""
    parse_choices(choices_str, skipped = String[], verbatim = String[]) -> NTuple{N, Tuple{String, String}}

Django `choices=((value, label), …)` -> PormG's choices tuple. Both `(...)` and `[...]` containers,
and both bracket styles for the inner pairs.

Rebased on the shared scanner (#342), which fixes an abort of exactly the kind this issue exists to
remove. The old body found pairs with `r"\\(([^()]+)\\)"` and split them on EVERY comma, so an
ordinary human label — `("APPLIED", "Committed, with caveats")` — produced three fragments and threw
`InvalidMigrationError` from *outside* the field-construction `try`. Nothing caught it, no file was
written, and every model in the file was lost. `split_field_options` does not split inside a string,
so that label now parses correctly.

A genuinely malformed element (a bare value where a pair belongs, or a 3-tuple) is appended to
`skipped` rather than thrown, so the caller can report it and keep going. That also makes
`choices=[["A", "Alpha"]]` — a list of *lists*, valid Django — import correctly, where it used to
yield an empty `choices=()` with no warning.

Two output channels, because they are two different problems and one message cannot state both.
`skipped` takes an element that is not a `(value, label)` pair at all — it is DROPPED. `verbatim`
takes a well-formed pair one of whose halves is not a single Python literal (`('a' + 'b', 'Labelled')`)
— that entry is KEPT, carrying source text rather than the value it denotes, and the caller reports
it with that reason (#501).

A gettext-wrapped LABEL is unwrapped before that test, matching `_parse_enum`, so the mainstream
`("A", _("Alpha"))` neither earns a report nor stores `_("Alpha")` as its display text.

Quotes are STRIPPED from both halves. They used to be kept as part of the value, so a Django
`("UP", "Upload")` imported as the four-character string `"UP"` — quote marks included. Nothing
downstream broke, because `choices` is Julia-side metadata that never reaches DDL and
`return_just_strings` strips quotes again before validating a default; but it is the wrong value, and
enum resolution produces the clean form, so one generated model would otherwise have carried two
spellings of the same concept.
"""
function parse_choices(choices_str::AbstractString, skipped::Vector{String} = String[],
                       verbatim::Vector{String} = String[])
  inner = _balanced_group(choices_str)
  if inner === nothing
    # Not a bracketed container. A bare NAME no longer arrives here from `parse_field_args` — #948
    # resolves `choices=STATUS_CHOICES` to its literal or drops and reports it first — but any other
    # unreadable value still does. There is nothing to read, and returning an empty tuple in silence
    # is how a field lost its entire enumeration with no trace.
    push!(skipped, String(strip(choices_str)))
    return ()
  end
  choices = ()
  for element in split_field_options(inner)
    el = String(strip(element))
    isempty(el) && continue
    if !(startswith(el, '(') || startswith(el, '['))
      push!(skipped, el)          # a bare value where a (value, label) pair belongs
      continue
    end
    pair = _balanced_group(el)
    if pair === nothing
      push!(skipped, el)
      continue
    end
    parts = split_field_options(pair)
    if length(parts) != 2
      push!(skipped, el)
      continue
    end
    value_raw = String(strip(parts[1]))
    # The LABEL is unwrapped from `_()` / `gettext_lazy()` first, exactly as `_parse_enum` does for
    # a `TextChoices` label (#501). Django's i18n spelling is the commonest label form there is, it
    # carries no schema meaning, and leaving it wrapped put the source text `_("Blue")` into the
    # generated file as the display string. Only the label: a VALUE is schema, and unwrapping one
    # would silently change what a row has to contain to match.
    label_raw = _unwrap_gettext(parts[2])
    # Anything still not ONE literal is kept as source text by `_strip_py_quotes` below — visibly
    # the source rather than a plausible-looking string, but not the value Python computes either.
    # Reported through its OWN channel: `skipped`'s only message says "not a (value, label) pair",
    # which is a true statement about a different problem, and #497 declined to bend it.
    (_is_py_literal(value_raw) && _is_py_literal(label_raw)) || push!(verbatim, el)
    # `_py_scalar_text` for the VALUE and `_strip_py_quotes` for the label — mirroring what
    # `_parse_enum` does with an enum member's value, which is the point. (Only that half: the two
    # diverge on purpose elsewhere, since `_parse_enum` can fall back to a label derived from the
    # member NAME and drops the option outright on a non-literal value, and an inline entry has
    # neither a name to derive from nor a sibling to lose.)
    #
    # A numeric value is stored as the number it DENOTES, so an inline `[(0x1F, "Hex")]` gives `"31"`
    # exactly as the `IntegerChoices` spelling of that enumeration does, rather than the source text
    # `"0x1F"`. Carrying the spelling is the defect `_py_number`'s docstring describes — an
    # enumeration no row can ever match, agreeing with a `default` that is wrong in the same way, so
    # `CharField`'s default-in-choices check passes and nothing is reported. It is also the second
    # spelling of one concept that this function's own docstring, just above, promises not to emit.
    choices = (choices..., (_py_scalar_text(value_raw), _strip_py_quotes(label_raw)))
  end
  return choices
end

"""
    split_field_options(field_options) -> Vector{String}

Split a call's argument text on its top-level commas, preserving quotes for `parse_value`.

Rebased on the shared scanner (#340). The hand-rolled version it replaces tracked `(`/`)` only —
not `[` or `{` — and had no backslash-escape handling, so `choices=[("A","a"), ("B","b")]` split at
the comma *between* the two tuples and produced two unparseable fragments.

A **trailing comma** yields no token (#346). Python allows one on every call, and PEP 8 encourages it
on a wrapped argument list — which is exactly the shape this hit:

```python
driverid = models.ForeignKey(
    Driver, on_delete=models.SET_NULL, null=True, blank=True,
    related_name='results', db_constraint=False,
)
```

The whitespace between that last comma and the `)` left the buffer non-empty, so an all-blank token
was pushed. `parse_field_args` reads a token with no `=` as the POSITIONAL argument, so that blank
overwrote the relation target and emitted `Models.ForeignKey("", …)` — a declaration that throws at
`set_models`. An empty argument does not exist in Python, so dropping blank tokens is a correction
with no legitimate case behind it; every caller (`_class_bases`, the constraint parsers) was
mis-reading them the same way.
"""
function split_field_options(field_options::AbstractString)
  tokens = String[]
  buffer = IOBuffer()
  st = _PyScan()

  i = firstindex(field_options)
  stop = lastindex(field_options)
  while i <= stop
    c = field_options[i]
    j = _py_step!(st, field_options, i)
    if c == ',' && st.depth == 0 && !_in_string(st)
      tok = String(strip(String(take!(buffer))))
      # This half is about the function's CONTRACT, not about a case anyone has hit: `f(a,,b)` is a
      # Python syntax error, so a blank token between two commas has no reachable source. Mutation-
      # tested and confirmed equivalent — deleting it fails nothing. It stays because "never emits a
      # blank token" is a rule every caller can rely on without asking where the blank came from,
      # whereas "drops a blank tail but keeps a blank middle" is a thing they would have to remember.
      # The TAIL guard below is the one with a real, tested case behind it.
      isempty(tok) || push!(tokens, tok)
    else
      # Copy the consumed span verbatim: a token may be several characters wide (`\"\"\"`), and the
      # quote characters themselves must survive for `parse_value` to strip them.
      print(buffer, field_options[i:prevind(field_options, j)])
    end
    i = j
  end

  if position(buffer) > 0
      # `position(buffer) > 0` is not the same question as "is there a token": the tail after a
      # trailing comma is the newline and indentation before the closing paren, which is bytes in
      # the buffer and nothing at all as an argument.
      tail = String(take!(buffer)) |> strip
      isempty(tail) || push!(tokens, String(tail))
  end

  return tokens
end

# ── Django `class Meta:` options (#19, #341) ──────────────────────────────────────────────────────
# `class Meta:` options are not field declarations, so they never reach `fields_dict`. These helpers
# read the isolated Meta block (`PyClass.meta`, #340) into an option table and map the three options
# that carry schema meaning — `db_table`, `constraints` and the legacy `unique_together` — onto
# PormG. Everything else is reported, never dropped in silence.

"""
    _parse_meta_options(meta) -> Dict{String, String}

Read a `class Meta:` block into `option => raw right-hand side`.

One pass over statements the block parser already isolated, rather than an `occursin` over the
class's whole text — which is what `parse_meta_unique_together` used to do, and why the word
`unique_together` appearing inside a docstring attached a constraint the model never declared.

A statement with no top-level `=` (the block's own docstring) is not an option and is skipped.
"""
function _parse_meta_options(meta::Vector{PyStmt})::Dict{String, String}
  out = Dict{String, String}()
  for s in meta
    parts = _split_top_level_assign(s.text)
    parts === nothing && continue
    lhs, rhs = parts
    Base.isidentifier(lhs) || continue
    out[lhs] = rhs
  end
  return out
end

"""
    _meta_string_literal(raw) -> Union{String, Nothing}

The value of a Meta option that must be a **literal** string, or `nothing`.

The literal check is not decoration. `parse_value` returns anything it cannot classify verbatim, so
a computed `db_table = f"{prefix}_enrolment"` would otherwise be applied as the *text*
`f"{prefix}_enrolment"` — a declaration pointing at a table whose name contains a brace.
"""
function _meta_string_literal(raw::AbstractString)::Union{String, Nothing}
  s = strip(raw)
  isempty(s) && return nothing
  (startswith(s, '"') || startswith(s, '\'')) || return nothing
  v = parse_value(s)
  v isa AbstractString || return nothing
  # A residual quote or a newline means the text was not a well-formed single-line literal, whatever
  # produced it. The case this actually catches is the TRIPLE-quoted one, which passes a naive
  # starts-with-a-quote test and names a table no database has. Since #497 `parse_value` returns it
  # untouched — `\"\"\"arch_legacy\"\"\"` verbatim, quotes and all — rather than stripping one
  # character per side into `\"\"arch_legacy\"\"`; both forms carry a quote, so this gate is what
  # refuses it either way, and it is still the gate doing the work.
  (occursin('\n', v) || occursin('"', v) || occursin('\'', v)) && return nothing
  return String(v)
end

# Meta options with no PormG equivalent, each with the reason stated once so the warning and the
# generated file's marker say the same thing.
const _META_OPTION_REASONS = Dict{String, String}(
  "ordering"              => "PormG orders per query, not per model",
  "verbose_name"          => "PormG models carry no display metadata",
  "verbose_name_plural"   => "PormG models carry no display metadata",
  "permissions"           => "PormG has no permission framework",
  "default_permissions"   => "PormG has no permission framework",
  "default_related_name"  => "PormG names reverse accessors per relation, not per model",
  "get_latest_by"         => "PormG orders per query, not per model",
  "base_manager_name"     => "PormG has no manager layer",
  "order_with_respect_to" => "PormG has no ordered-relation support",
  "app_label"             => "PormG resolves models per connection, not per app",
  "required_db_features"  => "PormG has no per-model backend gate",
  "select_on_save"        => "PormG has no per-model save strategy",
)

# Options this importer consumes itself, so they are never reported as dropped.
const _META_OPTIONS_CONSUMED = ("abstract", "proxy", "db_table", "managed", "constraints", "unique_together",
                                "indexes", "index_together")

# Django's `UniqueConstraint` arguments that PormG can honour. `violation_error_message` /
# `violation_error_code` only change Django's Python-side error text and have no effect on the
# index, so accepting and ignoring them is faithful. `condition=` is honoured since #934 when its
# `Q(...)` is one the CheckConstraint translator reads, and a positional expression when the
# functional-index translator reads it — `nulls_distinct=`, `deferrable=`, `include=` and `opclasses=`
# are still refused.
const _UNIQUE_CONSTRAINT_KWARGS = ("fields", "name", "condition", "violation_error_message", "violation_error_code")

# Django's `models.Index` arguments PormG can honour (#347, #29). There is no Django `Index` kwarg
# that is a pure no-op on the emitted index, so everything else is refused: `db_tablespace=` and the
# storage parameters of the PostgreSQL index classes (`fastupdate=`, `pages_per_range=`,
# `fillfactor=`, …) all change WHAT gets indexed or how — the same reject-rather-than-reinterpret
# rule `_parse_meta_constraints` documents. `condition=` is honoured since #29 part 2 when its
# `Q(...)` is one the CheckConstraint translator reads (#768), and `include=` since #934, as
# `Models.Index(include = …)`.
const _INDEX_KWARGS = ("fields", "name", "opclasses", "condition", "include")

# Django's index classes and the access method each one is (#29). `django.contrib.postgres.indexes`
# adds the five non-b-tree ones; `BloomIndex` is an extension's method PormG cannot declare.
const _DJANGO_INDEX_METHODS = Dict("Index" => "btree", "BTreeIndex" => "btree", "HashIndex" => "hash",
                                   "GistIndex" => "gist", "SpGistIndex" => "spgist",
                                   "GinIndex" => "gin", "BrinIndex" => "brin")

const _CONSTRAINT_CTOR_RE = r"^(?:[A-Za-z_]\w*\s*\.\s*)*([A-Za-z_]\w*)\s*\("

"""
    _one_line(s, limit = 120) -> String

Collapse whitespace and truncate, for text interpolated into a `# PormG:` marker.

A marker is a `#` comment in generated Julia, so it must be ONE line. Statement text is already
newline-folded by `_py_logical_lines`, but a *value* pulled out of one is not: a field name inside a
triple-quoted string keeps its newline, and a marker that spans two lines breaks the whole module.
Every site that interpolates source text into a marker goes through this — a file that will not
parse is a catastrophic outcome for a guard this cheap.
"""
_one_line(s::AbstractString, limit::Int = 120)::String =
  String(first(strip(replace(s, r"\s+" => " ")), limit))

# The longest a refusal's text runs in a warning's `reason` or a `# PormG:` marker (#1933). It holds
# the longest refusal a field constructor raises, the timestamp-shape one (#1932, about 300
# characters), with room to spare; the cap stays because a refusal can quote the value it refused.
const _REASON_LIMIT = 480

"""
    _reason_text(s) -> String

A refusal's text as one line, for a warning's `reason` and the marker that repeats it: `_one_line` at
`_REASON_LIMIT` characters, and a cut, when there is one, ends in `…` so a reader knows the sentence
goes on. It used to be `_one_line(…, 160)`, which stopped #1932's timestamp refusals mid-sentence (#1933).
"""
function _reason_text(s::AbstractString)::String
  line = _one_line(s, _REASON_LIMIT + 1)
  length(line) <= _REASON_LIMIT && return line
  return String(first(line, _REASON_LIMIT - 1)) * "…"
end

# Every `# PormG:` marker reaches the generated file through this, as ONE line. A marker is a `#`
# comment, so a line break inside it would end the comment and turn the rest of the text into code
# that runs when the models file is loaded — and some markers carry text derived from the imported
# `models.py` (a functional index's SQL names its `db_column`, #29 part 2). `_one_line` guards the
# sites it is called at; this guards every site, including the next one. Every character Julia or an
# editor may take as a line break is replaced, without truncating the marker.
_marker_line(m::AbstractString)::String =
  replace(m, "\r\n" => " ", '\r' => ' ', '\n' => ' ', '\v' => ' ', '\f' => ' ', '\u85' => ' ',
          ' ' => ' ', ' ' => ' ')

# A dropped entry's reason, as its marker joins it to the element (`— <reason>: <element>`): the refusal
# through `_reason_text`, so a long one ends in `…` rather than stopping mid-sentence with no mark, and
# without a final period, which would read `….: CheckConstraint(…)` before the colon (#1938).
_drop_reason(reason::AbstractString)::String = String(chopsuffix(_reason_text(reason), "."))

function _drop_constraint!(markers::Vector{String}, class_label::AbstractString,
                           element::AbstractString, reason::AbstractString)
  short = _one_line(element)
  reason = _drop_reason(reason)
  @warn "import: Meta.constraints entry dropped" class=class_label reason=reason constraint=short
  push!(markers, "# PormG: a constraint on '$(class_label)' was dropped — $(reason): $(short)")
  return markers
end

# The `Meta.indexes` sibling of `_drop_constraint!` (#347). Separate wording, because "a constraint
# was dropped" pointing at an index sends the reader to the wrong Meta option.
function _drop_index_decl!(markers::Vector{String}, class_label::AbstractString,
                           element::AbstractString, reason::AbstractString)
  short = _one_line(element)
  reason = _drop_reason(reason)
  @warn "import: Meta.indexes entry dropped" class=class_label reason=reason index=short
  push!(markers, "# PormG: an index on '$(class_label)' was dropped — $(reason): $(short)")
  return markers
end

"""
    _claim_index_name!(taken, name, markers, class_label, kind, cols) -> Union{String, Nothing}

Reserve an explicit index name for one generated file, returning it — or `nothing` when another
model in the same import already claimed it, so PormG derives one per table instead (#347).

An index name is **unique per database** on SQLite and per schema on PostgreSQL. Until #161 both DDL
emitters rendered `CREATE [UNIQUE] INDEX IF NOT EXISTS`, so a name reused across two models did not
fail — the second `CREATE` was a **silent no-op** and that table simply never got its index. The
planner now refuses the duplicate before planning anything (`_check_composite_names`), which makes
this guard the difference between an imported models file that plans and one that does not.

Django makes this easy to hit without writing it. An abstract base's *whole* `Meta` is installed on
every child that declares none of its own (`_effective_meta`), so one
`Meta.indexes = [Index(fields=…, name="base_x")]` on a base with three children emits that same name
three times. Django rejects it at system-check time (`models.E030`); this importer has no check
framework, so the guard lives here.

Dropping the NAME rather than the declaration is the deliberate direction: every child keeps its
index, PormG derives `<table>_<cols>_idx` / `_uniq`, which is unique per table by construction, and
the report says which name was surrendered. It is what Django's own `%(app_label)s_%(class)s_…`
name placeholders exist to achieve.

Only EXPLICIT names are registered. A derived name already carries its table, so it cannot collide
with another model's derived name.
"""
function _claim_index_name!(taken::Set{String}, name::Union{String, Nothing},
                            markers::Vector{String}, class_label::AbstractString,
                            kind::AbstractString, cols::Vector{String})::Union{String, Nothing}
  name === nothing && return nothing
  if name in taken
    # Says "another declaration", not "another model": the registry is also consulted for two
    # declarations on the SAME class that share a name, and blaming a different model there would
    # send the reader to the wrong `models.py`.
    @warn "import: index name is already claimed in this import; importing with a derived name" name=name class=class_label kind=kind
    push!(markers, "# PormG: the $(kind) over ($(_one_line(join(cols, ", "), 200))) on '$(class_label)' kept its " *
                   "columns but LOST its name '$(_one_line(name))' — another declaration in this " *
                   "import already claims that name, and an index name is unique per database. " *
                   "PormG derives one from the table and columns instead.")
    return nothing
  end
  push!(taken, name)
  return name
end

"""
    _parse_meta_constraints(raw, fields_dict, class_label, markers)
        -> (Vector{UniqueConstraint}, Vector{Tuple{CheckConstraint, String}})

Django `Meta.constraints = [...]` → PormG composite uniqueness, plus the `CheckConstraint`s whose
`Q(...)` translates to SQL (#768) — each paired with its source text, so the caller can report the
one that fails to apply.

Argument acceptance is a **whitelist**, and that is the point of this function rather than an
incidental detail. A Django `UniqueConstraint(fields=…, condition=Q(active=True))` — a *partial*
unique index — imported as an unconditional one would start silently rejecting rows the live
database accepts. Since #934 `Models.UniqueConstraint` declares `condition` and `expressions`, so a
condition the CheckConstraint translator reads and an expression the functional-index translator
reads are carried over exactly, and anything else drops the constraint. `nulls_distinct=` and
`deferrable=` are still refused. Rejecting anything outside the whitelist means a Django option this
importer has never met is refused rather than quietly reinterpreted, which is the only direction that
fails safe.

Each entry is judged on its own: one rejected constraint never takes its siblings with it.
"""
function _parse_meta_constraints(raw::AbstractString, fields_dict::Dict{Symbol, Any},
                                 class_label::AbstractString, markers::Vector{String})
  out = Models.UniqueConstraint[]
  checks = Tuple{Models.CheckConstraint, String}[]
  inner = _balanced_group(raw)
  if inner === nothing
    @warn "import: Meta.constraints is not a list or tuple literal; dropped" class=class_label
    push!(markers, "# PormG: Meta.constraints on '$(class_label)' could not be read — dropped.")
    return out, checks
  end

  for element in split_field_options(inner)
    el = String(strip(element))
    isempty(el) && continue

    m = match(_CONSTRAINT_CTOR_RE, el)
    ctor = m === nothing ? "" : String(m.captures[1])
    if ctor == "CheckConstraint"
      # #768: the simple `Q(...)` shapes translate to SQL; anything else — and a mistranslated
      # condition is a schema that silently accepts or refuses the wrong rows — keeps the #742 stub,
      # with the constraint's name carried into the marker and the reason it was not translated.
      check = _translate_django_check(el, fields_dict)
      if check isa Models.CheckConstraint
        push!(checks, (check, el))
        continue
      end
      nm = match(r"\bname\s*=\s*['\"]([^'\"]+)['\"]", el)
      name = nm === nothing ? "<name>" : String(nm.captures[1])
      _drop_constraint!(markers, class_label, el,
        "CheckConstraint was not translated to SQL ($(check)) — declare it as " *
        "Models.CheckConstraint(condition = \"<SQL>\", name = \"$(name)\")")
      continue
    end
    if ctor != "UniqueConstraint"
      _drop_constraint!(markers, class_label, el,
        isempty(ctor) ? "it is not a constraint constructor" : "$(ctor) has no PormG equivalent")
      continue
    end

    args = _balanced_group(el)
    if args === nothing
      _drop_constraint!(markers, class_label, el, "its argument list could not be read")
      continue
    end

    kwargs = Dict{String, String}()
    expressions = String[]
    bare = String[]          # the members that are only a field, as `fields = …` spells it
    reason::Union{String, Nothing} = nothing
    for tok in split_field_options(args)
      t = String(strip(tok))
      isempty(t) && continue
      kv = _split_top_level_assign(t)
      if kv === nothing
        # `UniqueConstraint(Lower("name"), name="x")` — a FUNCTIONAL unique constraint (#934), through
        # the functional-index translator; anything it cannot read exactly drops the constraint, since
        # indexing the column itself would be a different, stricter rule.
        ex = _translate_index_expression(t, fields_dict)
        if ex isa _QUntranslatable
          reason = "its expression `$(t)` is not translated — $(ex.why); declare it by hand as " *
                   "Models.UniqueConstraint(expressions = …)"
          break
        end
        push!(expressions, ex)
        b = _bare_index_field(t)
        b === nothing || push!(bare, b)
        continue
      end
      k, v = kv
      if !(k in _UNIQUE_CONSTRAINT_KWARGS)
        reason = "`$(k)=` changes what the index means and PormG cannot express it"
        break
      end
      kwargs[k] = v
    end
    if reason !== nothing
      _drop_constraint!(markers, class_label, el, reason)
      continue
    end

    # #934: a partial unique constraint's `Q(...)`, through the CheckConstraint translator — the same
    # whitelist, so a condition it cannot read exactly on both engines drops the constraint.
    condition = nothing
    if haskey(kwargs, "condition")
      condition = try
        _q_expression(kwargs["condition"], fields_dict).sql
      catch e
        e isa _QUntranslatable || rethrow()
        _drop_constraint!(markers, class_label, el, "its `condition=` is not translated — $(e.why)")
        continue
      end
    end
    # Members that are only fields — `F()` or a bare string — are a constraint over `fields`, exactly.
    # Not a descending one (`F("x").desc()`): `UniqueConstraint(fields = …)` has no direction, so that
    # member stays an expression, `"x" DESC`, as Django renders it (found in security review).
    if !isempty(expressions) && length(bare) == length(expressions) && !haskey(kwargs, "fields") &&
       !any(b -> startswith(b, "-"), bare)
      kwargs["fields"] = "[" * join(("\"" * b * "\"" for b in bare), ", ") * "]"
      empty!(expressions)
    end
    cname = haskey(kwargs, "name") ? _meta_string_literal(kwargs["name"]) : nothing
    if !isempty(expressions) || condition !== nothing
      # Django's rules, which it raises itself: expressions exclude `fields=`, and both kinds are named.
      if !isempty(expressions) && haskey(kwargs, "fields")
        _drop_constraint!(markers, class_label, el, "it mixes expressions with `fields=`, which Django refuses")
        continue
      end
      if cname === nothing
        _drop_constraint!(markers, class_label, el,
          "a $(isempty(expressions) ? "partial" : "functional") constraint needs a `name=` string literal")
        continue
      end
      # Django substitutes `%(class)s` per model; the placeholder text would name a second index.
      if occursin("%(", cname)
        _drop_constraint!(markers, class_label, el, "its name uses a %(…)s placeholder")
        continue
      end
    end
    if !isempty(expressions)
      try
        push!(out, Models.UniqueConstraint(expressions = expressions, condition = condition, name = cname))
      catch e
        e isa ModelDefinitionError || rethrow()
        _drop_constraint!(markers, class_label, el, replace(sprint(showerror, e), "\n" => " "))
      end
      continue
    end

    if !haskey(kwargs, "fields")
      _drop_constraint!(markers, class_label, el, "it declares no `fields=`")
      continue
    end
    fields_inner = _balanced_group(kwargs["fields"])
    if fields_inner === nothing
      _drop_constraint!(markers, class_label, el, "its `fields=` is not a list or tuple literal")
      continue
    end

    declared = _clean_constraint_field_names(split_field_options(fields_inner))
    if isempty(declared)
      _drop_constraint!(markers, class_label, el, "its `fields=` is empty")
      continue
    end
    resolved = String[]
    unknown = nothing
    for name in declared
      r = _resolve_django_constraint_field(name, fields_dict)
      if r === nothing
        unknown = name
        break
      end
      push!(resolved, r)
    end
    if unknown !== nothing
      _drop_constraint!(markers, class_label, el, "field '$(unknown)' matches no imported field")
      continue
    end

    # Django requires `name=`; a computed one (an f-string, a call) is not a literal we can carry,
    # so a plain constraint is imported with an auto-derived name rather than dropped — the index is
    # what matters, its identifier is not. (A partial one was dropped above: it needs its name.)
    if haskey(kwargs, "name") && cname === nothing
      @warn "import: UniqueConstraint name is not a string literal; importing with a derived name" class=class_label value=kwargs["name"]
    end
    try
      push!(out, Models.UniqueConstraint(fields = resolved, name = cname, condition = condition))
    catch e
      # A duplicate-field or empty-name rejection from the constructor: report THIS constraint and
      # keep the rest, rather than losing every constraint on the model to one bad entry.
      _drop_constraint!(markers, class_label, el, replace(sprint(showerror, e), "\n" => " "))
    end
  end
  return out, checks
end

#───────────────────────────────────────────────────────────────────────────────
# Django `CheckConstraint(check=Q(...))` → SQL (#768)
#───────────────────────────────────────────────────────────────────────────────
# A deliberately small grammar, because the failure direction is asymmetric: a CHECK the importer
# declines is a marker the developer fills in, while a CHECK it mistranslates is a schema that
# silently accepts or refuses the wrong rows. So the translator is a WHITELIST, at every level — the
# lookups, the value literals, and which literal may meet which field — and anything outside it
# keeps the #742 stub. The admitted shapes are the ones whose SQL means the same thing on both
# engines:
#
# - `exact` / `in` on text, number and boolean fields; `gt`/`gte`/`lt`/`lte`/`range` on NUMBER fields
#   only — an ordering comparison on text depends on the collation, which differs between
#   PostgreSQL and SQLite. An INTEGER column takes only integral literals: Django runs `int()` on the
#   value (and `math.ceil` for `gte`/`lt`), so `Q(laps__gt=1.5)` is `laps > 1` there, not `> 1.5`;
# - `isnull=True/False` and `exact=None` on any column;
# - `F("other")` on the right of `exact`/`gt`/`gte`/`lt`/`lte`, between two fields of the same family.
#   Dates, times, decimals and durations are not a family here: SQLite stores them in more than one
#   representation, so two such columns do not compare there as they do on PostgreSQL.
#
# A column is written bare when it is a plain lower-case name no engine reserves (`_portable_bare_name`),
# and double-quoted, as Django renders it, otherwise (#1368). Bare, because a double-quoted name is a
# string literal on MySQL; quoted otherwise, because a bare `user` on PostgreSQL is `CURRENT_USER`, not a
# column, and no other spelling names it on every engine — `makemigrations` on MySQL refuses such a
# declaration. A database Django built still matches: the planner compares `"laps"` and `laps` as one
# (`_comparable_sql_text`).

# The lookups the translator admits; `exact` is also what a bare `field=value` means.
const _Q_LOOKUPS = ("exact", "gt", "gte", "lt", "lte", "in", "isnull", "range")
const _Q_ORDERING = Dict("gt" => ">", "gte" => ">=", "lt" => "<", "lte" => "<=")

# Raised inside the translator, caught at its entry point; `why` becomes the marker's reason.
struct _QUntranslatable <: Exception
  why::String
end
_q_fail(why::AbstractString) = throw(_QUntranslatable(String(why)))

# The family a field's values compare in, or `:other` when no literal may meet it.
function _q_family(field)::Symbol
  field isa Union{Models.sIDField, Models.sIntegerField, Models.sBigIntegerField,
                  Models.sPositiveSmallIntegerField, Models.sPositiveIntegerField} && return :int
  field isa Models.sFloatField && return :float
  field isa Union{Models.sCharField, Models.sTextField, Models.sEmailField, Models.sSlugField,
                  Models.sURLField} && return :text
  field isa Models.sBooleanField && return :bool
  return :other
end

_q_ident(col::AbstractString)::String =
  _portable_bare_name(col) ? String(col) : "\"" * replace(col, "\"" => "\"\"") * "\""

_q_numeric(fam::Symbol)::Bool = fam in (:int, :float)

# May this right-hand side meet a field of family `fam` and mean on both engines what it means in
# Django? A number needs a number field — and an integral one, for an integer field; a string a text
# field; a boolean a boolean field; an `F()` a field of the same family (either number family).
function _q_admits(fam::Symbol, val)::Bool
  val.kind == :number && return fam == :float || (fam == :int && val.integral)
  val.kind == :text && return fam == :text
  val.kind == :bool && return fam == :bool
  val.kind == :column && return _q_numeric(fam) ? _q_numeric(val.family) : (fam in (:text, :bool) && val.family == fam)
  return false
end

# A string literal whose every backslash escape is one `_py_unescape` decodes as Python does. `\\`,
# `\'` and `\"` are; `\x41`, `\u00e9`, `\N{…}` and octal escapes are left verbatim by it, so the SQL
# would compare against the backslash text instead of the character. `\n`, `\t` and `\r` decode, and
# the caller refuses them for what they decode to.
function _q_plain_escapes(t::AbstractString)::Bool
  i = firstindex(t)
  while i <= lastindex(t)
    if t[i] == '\\'
      j = nextind(t, i)
      j > lastindex(t) && return false
      t[j] in ('\\', '\'', '"', 'n', 't', 'r') || return false
      i = nextind(t, j)
    else
      i = nextind(t, i)
    end
  end
  return true
end

# The column and family a Django field name resolves to, or a failure naming it.
function _q_column(name::AbstractString, fields::Dict{Symbol, Any})
  name == "pk" && _q_fail("`pk` is not resolved to a column")
  occursin(r"^[A-Za-z_]\w*$", name) || _q_fail("`$(name)` is not a field name")
  key = _resolve_django_constraint_field(name, fields)
  key === nothing && _q_fail("field `$(name)` matches no imported field")
  field = fields[Symbol(key)]
  Models.is_many_to_many_field(field) && _q_fail("`$(name)` is a ManyToManyField, which has no column")
  col = Models.field_db_column(field, key)
  # A `db_column` arrives from the imported source with its escapes decoded, so `"a\nb"` holds a real
  # line break. No column is named that way on purpose, and the SQL it would be quoted into is copied
  # into comments and DDL — refuse it, as `_q_value` refuses a control character in a literal.
  any(iscntrl, col) && _q_fail("the column of `$(name)` carries a control character")
  return (sql = _q_ident(col), family = _q_family(field), field = field)
end

# The index of the bracket closing the one that opens at `open_i`, or `nothing`. Quote-aware.
function _q_group_end(s::AbstractString, open_i::Int)::Union{Int, Nothing}
  st = _PyScan()
  i = open_i
  while i <= lastindex(s)
    c = s[i]
    was_in_string = _in_string(st)
    j = _py_step!(st, s, i)
    !was_in_string && st.depth == 0 && c in (')', ']', '}') && return i
    i = j
  end
  return nothing
end

# One right-hand side: a literal, `None`, or `F("field")`. Lists are the caller's (`in`/`range`).
function _q_value(v::AbstractString, fields::Dict{Symbol, Any})
  t = String(strip(v))
  t == "None" && return (kind = :null, sql = "NULL", family = :none, integral = false)
  t == "True" && return (kind = :bool, sql = "TRUE", family = :bool, integral = false)
  t == "False" && return (kind = :bool, sql = "FALSE", family = :bool, integral = false)
  # A number literal starts with a digit (after an optional sign, or a leading `.`): `_py_number`
  # strips every `_`, so `_1` — a NAME in Python, a constant this importer cannot see — would read as 1.
  if occursin(r"^[+-]?(?:\d|\.\d)", t)
    n = _py_number(t)
    n === nothing && _q_fail("`$(t)` is not a number literal")
    return (kind = :number, sql = string(n), family = :number, integral = n isa Int || isinteger(n))
  end
  if _py_quoted_literal(t)
    _q_plain_escapes(t) || _q_fail("string `$(t)` uses an escape sequence PormG does not decode")
    s = _py_unquote(t)
    any(iscntrl, s) && _q_fail("string `$(t)` carries a control character")
    return (kind = :text, sql = "'" * replace(s, "'" => "''") * "'", family = :text, integral = false)
  end
  m = match(r"^(?:models\s*\.\s*)?F\s*\(\s*(.*?)\s*\)$", t)
  if m !== nothing && _py_quoted_literal(m.captures[1])
    col = _q_column(_py_unquote(m.captures[1]), fields)
    return (kind = :column, sql = col.sql, family = col.family, integral = false)
  end
  _q_fail("`$(t)` is not a literal or a plain F() reference")
end

# The elements of a list or tuple literal, each a literal (no `None`, no `F()`).
function _q_list(v::AbstractString, fields::Dict{Symbol, Any})
  t = String(strip(v))
  ok = !isempty(t) && first(t) in ('[', '(') && _q_group_end(t, firstindex(t)) == lastindex(t)
  ok || _q_fail("`$(t)` is not a list or tuple literal")
  inner = t[nextind(t, firstindex(t)):prevind(t, lastindex(t))]
  vals = [_q_value(e, fields) for e in split_field_options(inner)]
  isempty(vals) && _q_fail("`$(t)` is empty")
  # `("caution")` is the string itself in Python, not a one-element tuple — Django's `in` would iterate
  # its characters. Only the trailing comma makes it a tuple.
  first(t) == '(' && length(vals) == 1 && !endswith(rstrip(inner), ",") &&
    _q_fail("`$(t)` is a parenthesised value, not a tuple")
  any(x -> x.kind in (:null, :column), vals) && _q_fail("`$(t)` holds a None or an F()")
  return vals
end

# One `field__lookup=value` keyword of a `Q(...)`. Only a BETWEEN counts as a compound: its own
# `AND` is correct SQL beside another one, but it is not how anyone would write it.
function _q_leaf(k::AbstractString, v::AbstractString, fields::Dict{Symbol, Any})
  return (sql = _q_leaf_sql(k, v, fields), compound = endswith(k, "__range"))
end

function _q_leaf_sql(k::AbstractString, v::AbstractString, fields::Dict{Symbol, Any})::String
  startswith(k, "_") && _q_fail("`$(k)=` is a Q() option, not a lookup")
  parts = split(k, "__")
  lookup = length(parts) > 1 && parts[end] in _Q_LOOKUPS ? String(pop!(parts)) : "exact"
  length(parts) == 1 || _q_fail("`$(k)` is not a field of this model with one of the lookups " *
                                "$(join(_Q_LOOKUPS, ", "))")
  col = _q_column(parts[1], fields)
  fam = col.family

  if lookup == "isnull"
    val = _q_value(v, fields)
    val.kind == :bool || _q_fail("`$(k)=` takes True or False")
    return col.sql * (val.sql == "TRUE" ? " IS NULL" : " IS NOT NULL")
  elseif lookup == "in"
    vals = _q_list(v, fields)
    fam in (:int, :float, :text, :bool) && all(x -> _q_admits(fam, x), vals) ||
      _q_fail("`$(k)=` mixes a value with a field it cannot be compared to exactly on both engines")
    return col.sql * " IN (" * join((x.sql for x in vals), ", ") * ")"
  elseif lookup == "range"
    vals = _q_list(v, fields)
    length(vals) == 2 || _q_fail("`$(k)=` takes exactly two bounds")
    _q_numeric(fam) && all(x -> x.kind == :number && _q_admits(fam, x), vals) ||
      _q_fail("`$(k)=` is translated over number fields only, with integral bounds on an integer field")
    return col.sql * " BETWEEN " * vals[1].sql * " AND " * vals[2].sql
  end

  val = _q_value(v, fields)
  if lookup == "exact"
    val.kind == :null && return col.sql * " IS NULL"
    _q_admits(fam, val) ||
      _q_fail("`$(k)=` compares a field to a value it cannot be compared to exactly on both engines")
    # #934: Django's `Exact.as_sql` renders a boolean field against a literal True/False as the bare
    # column (`WHERE "enabled"`) or its negation (`NOT "enabled"`), never `= TRUE`. Writing its shape
    # (the name bare since #1368, which the planner compares as the quoted one) is what lets an imported
    # CHECK or partial index match the text a Django-built SQLite database stores, instead of being
    # replaced (a table rebuild, for a CHECK) or refused by name.
    fam == :bool && val.kind == :bool && return val.sql == "TRUE" ? col.sql : "NOT " * col.sql
    return col.sql * " = " * val.sql
  end
  # gt / gte / lt / lte
  if !(_q_numeric(fam) && val.kind in (:number, :column) && _q_admits(fam, val))
    fam == :int && val.kind == :number &&
      _q_fail("`$(k)=` compares an integer field to a fractional literal; an integer field takes integral literals")
    _q_fail("`$(k)=` is an ordering comparison, translated over number fields only")
  end
  return col.sql * " " * _Q_ORDERING[lookup] * " " * val.sql
end

# A recursive-descent reader over Python's `|` < `&` < `~` precedence. Each producer returns the SQL
# and whether it is a compound — compounds are parenthesised wherever they nest, and the outermost
# one is not, so the stored condition reads like a hand-written one.
mutable struct _QReader
  s::String
  i::Int
  fields::Dict{Symbol, Any}
  depth::Int      # nesting so far; bounded, so a pathological input is a stub, not a StackOverflowError
end

# CPython itself refuses source nested much past 200 levels, so no real models.py comes near this.
const _Q_MAX_DEPTH = 100
# The depth one level below `r`. Siblings share their parent's depth, so this bounds NESTING, not size.
function _q_child_depth(r::_QReader)::Int
  r.depth + 1 > _Q_MAX_DEPTH && _q_fail("the Q() expression is nested more than $(_Q_MAX_DEPTH) levels deep")
  return r.depth + 1
end

function _q_peek(r::_QReader)::Char
  while r.i <= lastindex(r.s) && isspace(r.s[r.i])
    r.i = nextind(r.s, r.i)
  end
  return r.i <= lastindex(r.s) ? r.s[r.i] : '\0'
end

_q_wrap(x) = x.compound ? "(" * x.sql * ")" : x.sql

function _q_binary(r::_QReader, op::Char, sqlop::String, operand)
  parts = [operand(r)]
  while _q_peek(r) == op
    r.i = nextind(r.s, r.i)
    push!(parts, operand(r))
  end
  length(parts) == 1 && return parts[1]
  return (sql = join((_q_wrap(p) for p in parts), sqlop), compound = true)
end

_q_or(r::_QReader) = _q_binary(r, '|', " OR ", _q_and)
_q_and(r::_QReader) = _q_binary(r, '&', " AND ", _q_not)

function _q_not(r::_QReader)
  if _q_peek(r) == '~'
    r.i = nextind(r.s, r.i)
    outer = r.depth
    r.depth = _q_child_depth(r)
    inner = _q_not(r)
    r.depth = outer
    # Self-delimiting: NOT binds tighter than AND/OR, and its operand is parenthesised.
    return (sql = "NOT (" * inner.sql * ")", compound = false)
  end
  return _q_atom(r)
end

function _q_atom(r::_QReader)
  c = _q_peek(r)
  if c == '('
    close_i = _q_group_end(r.s, r.i)
    close_i === nothing && _q_fail("unbalanced parentheses")
    inner = _q_expression(r.s[nextind(r.s, r.i):prevind(r.s, close_i)], r.fields, _q_child_depth(r))
    r.i = nextind(r.s, close_i)
    return inner
  end
  m = match(r"^(?:models\s*\.\s*)?Q\s*\(", SubString(r.s, r.i))
  m === nothing && _q_fail("`$(_one_line(SubString(r.s, r.i), 40))` is not a Q() expression")
  open_i = prevind(r.s, r.i + ncodeunits(m.match))
  close_i = _q_group_end(r.s, open_i)
  close_i === nothing && _q_fail("unbalanced parentheses")
  args = split_field_options(r.s[nextind(r.s, open_i):prevind(r.s, close_i)])
  r.i = nextind(r.s, close_i)
  isempty(args) && _q_fail("an empty Q() matches every row")
  # Q(a, b, x=1) is the AND of its children, positional ones first — Django's own order.
  children = map(args) do a
    kv = _split_top_level_assign(a)
    kv === nothing ? _q_expression(a, r.fields, _q_child_depth(r)) : _q_leaf(kv[1], kv[2], r.fields)
  end
  length(children) == 1 && return children[1]
  return (sql = join((_q_wrap(ch) for ch in children), " AND "), compound = true)
end

# A whole Q expression; trailing text (an operator PormG does not read, say) is a failure.
function _q_expression(s::AbstractString, fields::Dict{Symbol, Any}, depth::Int = 0)
  r = _QReader(String(s), firstindex(s), fields, depth)
  x = _q_or(r)
  _q_peek(r) == '\0' || _q_fail("`$(_one_line(SubString(r.s, r.i), 40))` is not part of a Q() expression")
  return x
end

"""
    _translate_django_check(element, fields_dict) -> Union{CheckConstraint, String}

One Django `CheckConstraint(...)` as a `Models.CheckConstraint` with an SQL condition over the
model's physical columns, or the reason it was not translated (#768). See the grammar note above.
"""
function _translate_django_check(element::AbstractString, fields::Dict{Symbol, Any})::Union{Models.CheckConstraint, String}
  args = _balanced_group(element)
  args === nothing && return "its argument list could not be read"
  kwargs = Dict{String, String}()
  for tok in split_field_options(args)
    kv = _split_top_level_assign(tok)
    kv === nothing && return "it takes a positional argument"
    kv[1] in ("check", "condition", "name", "violation_error_message", "violation_error_code") ||
      return "`$(kv[1])=` is not translated"
    kwargs[kv[1]] = kv[2]
  end
  haskey(kwargs, "check") && haskey(kwargs, "condition") && return "it declares both `check=` and `condition=`"
  q = get(kwargs, "condition", get(kwargs, "check", nothing))
  q === nothing && return "it declares no condition"
  name = haskey(kwargs, "name") ? _meta_string_literal(kwargs["name"]) : nothing
  name === nothing && return "its `name=` is not a string literal"
  # Django substitutes `%(app_label)s` / `%(class)s` per model; the live constraint carries the
  # substituted name, so the placeholder text would declare a second CHECK beside it.
  occursin("%(", name) && return "its name uses a %(…)s placeholder"
  condition = try
    _q_expression(q, fields).sql
  catch e
    e isa _QUntranslatable || rethrow()
    return e.why
  end
  return try
    Models.CheckConstraint(condition = condition, name = name)
  catch e
    e isa ModelDefinitionError || rethrow()
    "the translated condition was refused: $(sprint(showerror, e))"
  end
end

"""
    _resolve_index_group(declared, fields_dict, class_label, markers, element; allow_desc = false)
        -> Union{Vector{String}, Nothing}

Resolve one Django index's declared field names to imported PormG field names, or `nothing` when the
index cannot be imported (the caller drops it and moves on). Shared by `Meta.indexes` and
`Meta.index_together`, which differ only in how the names are spelled out.

Two things beyond "the field does not exist":

  * **A `-` prefix is descending order.** `Index(fields=["-year"])` is not the index over `year`.
    With `allow_desc` (`Meta.indexes`, #29) the prefix is kept on the resolved name, which is how
    `Models.Index(fields = …)` declares a descending column; without it (`index_together`, which
    has no such spelling) the group is refused rather than imported as a differently-ordered index.
  * **A plain `Models.Index` needs two columns.** Django's one-field plain `Meta.indexes` entry is
    exactly `db_index = True`, so the caller translates it rather than dropping it — this function
    reports the arity back by returning the resolved vector and letting the caller branch on it.
"""
function _resolve_index_group(declared::Vector{String}, fields_dict::Dict{Symbol, Any},
                              class_label::AbstractString, markers::Vector{String},
                              element::AbstractString; allow_desc::Bool = false)::Union{Vector{String}, Nothing}
  if isempty(declared)
    _drop_index_decl!(markers, class_label, element, "it names no fields")
    return nothing
  end
  resolved = String[]
  for name in declared
    desc = startswith(name, "-")
    if desc && !allow_desc
      _drop_index_decl!(markers, class_label, element,
        "'$(_one_line(name))' is a DESCENDING column, which index_together cannot declare")
      return nothing
    end
    bare = desc ? name[nextind(name, firstindex(name)):end] : name
    r = _resolve_django_constraint_field(bare, fields_dict)
    if r === nothing
      _drop_index_decl!(markers, class_label, element,
        "field '$(_one_line(bare))' matches no imported field")
      return nothing
    end
    # #29: the direction rides on the resolved name, as `Models.Index(fields = …)` spells it.
    push!(resolved, desc ? "-" * r : r)
  end
  return resolved
end

# #29 part 2: the SQL an imported functional or partial index carries is Django's spelling, which a
# database Django ALREADY built stores rewritten on PostgreSQL (`lower(nickname::text)`) — and a
# partial predicate may differ on SQLite too (`WHERE "enabled"`). Such an index is hand-made to PormG,
# and `makemigrations` refuses its name for this text, printing the declaration that adopts it. Say
# so beside the declaration, where the reader will look.
_note_django_text_index!(markers::Vector{String}, class_label::AbstractString, name::AbstractString, kind::Symbol) =
  push!(markers, "# PormG: index '$(_one_line(name))' on '$(class_label)' is $(kind) and carries Django's SQL. Against a " *
                 "database Django already built, makemigrations may refuse the name and print the database's " *
                 "own text: replace this declaration with that one (or with what generate_models_from_db writes).")

# A positional index member that is only a field — `F("a")` or `"a"`, optionally `.asc()` / `.desc()` —
# as the name `Models.Index(fields = …)` takes: `"a"`, or `"-a"` for descending. `nothing` otherwise.
function _bare_index_field(t::AbstractString)::Union{String, Nothing}
  s = String(strip(t))
  prefix = ""
  m = match(r"^(.*)\.\s*(asc|desc)\s*\(\s*\)$"s, s)
  if m !== nothing
    s = String(strip(m.captures[1]))
    m.captures[2] == "desc" && (prefix = "-")
  end
  fm = match(r"^(?:models\s*\.\s*)?F\s*\(\s*(.*?)\s*\)$"s, s)
  fm === nothing || (s = String(fm.captures[1]))
  _py_quoted_literal(s) || return nothing
  name = _py_unquote(s)
  occursin(r"^[A-Za-z_]\w*$", name) || return nothing
  return prefix * name
end

"""
    _translate_index_expression(t, fields_dict) -> Union{String, _QUntranslatable}

One positional expression of a Django index as the SQL index member Django itself emits (#29 part 2),
or why it is not translated. A whitelist, as the `Q(...)` translator is: `F("field")`,
`Lower(…)` / `Upper(…)` over a field or an `F()`, and a bare string (Django's own shorthand for
`F()`), each optionally `.asc()` / `.desc()`. The column is
written as `_q_ident` writes it (bare where portable, #1368) and the function upper-cased — Django's own
spelling, which the planner compares with Django's double-quoted text as one, so a Django-built SQLite schema
compares equal and is adopted rather than re-created. Anything else (`Collate`, `OpClass`, another
function, arithmetic) is reported; the caller drops the index.
"""
function _translate_index_expression(t::AbstractString, fields::Dict{Symbol, Any})::Union{String, _QUntranslatable}
  s = String(strip(t))
  dir = ""
  m = match(r"^(.*)\.\s*(asc|desc)\s*\(\s*\)$"s, s)
  if m !== nothing
    s = String(strip(m.captures[1]))
    dir = m.captures[2] == "desc" ? " DESC" : " ASC"
  end
  try
    # Django turns a positional STRING into `F(...)` (`Index.__init__`), so `Index("licence_no", …)` names a column.
    _py_quoted_literal(s) && return _q_column(_py_unquote(s), fields).sql * dir
    fm = match(r"^(?:models\s*\.\s*)?F\s*\(\s*(.*?)\s*\)$"s, s)
    if fm !== nothing
      _py_quoted_literal(fm.captures[1]) || _q_fail("`F(...)` does not name a field")
      return _q_column(_py_unquote(fm.captures[1]), fields).sql * dir
    end
    lm = match(r"^(?:(?:models\s*\.\s*)?functions\s*\.\s*)?(Lower|Upper)\s*\(\s*(.*?)\s*\)$"s, s)
    lm === nothing && _q_fail("only F(), Lower() and Upper() over a field are translated")
    arg = String(lm.captures[2])
    inner = match(r"^(?:models\s*\.\s*)?F\s*\(\s*(.*?)\s*\)$"s, arg)
    inner === nothing || (arg = String(inner.captures[1]))
    _py_quoted_literal(arg) || _q_fail("`$(lm.captures[1])(...)` does not name a field")
    col = _q_column(_py_unquote(arg), fields)
    col.family == :text || _q_fail("`$(lm.captures[1])(...)` is over a field that is not text")
    return uppercase(lm.captures[1]) * "(" * col.sql * ")" * dir
  catch e
    e isa _QUntranslatable || rethrow()
    return e
  end
end

"""
    _parse_meta_indexes(raw, fields_dict, class_label, markers) -> (Vector{Index}, Vector{String})

Django `Meta.indexes = [...]` → PormG composite indexes (#347).

Returns **two** collections, because Django's one option covers two PormG spellings:

 1. the multi-column entries, as `Models.Index` objects;
 2. the field names of the *single*-column entries, which the caller marks `db_index = true` — an
    exact translation, not a degradation. `Models.Index` rejects one field on purpose (a one-column
    `CREATE INDEX` reads back as `db_index`, so declaring it as an `Index` would churn), and Django's
    `Index(fields=["x"])` and `x = models.CharField(db_index=True)` emit the same DDL anyway.

Argument acceptance is a **whitelist** (`_INDEX_KWARGS`), for the reason spelled out in
`_parse_meta_constraints`: an unrecognised Django kwarg is refused rather than reinterpreted. The
constructor is checked too: `GinIndex`, `BrinIndex` and the other `django.contrib.postgres.indexes`
classes become `method = …` (#29, `_DJANGO_INDEX_METHODS`), and anything else — `BloomIndex`, a
project's own subclass — is reported and skipped. A `-field` is a descending column and `opclasses=`
carries over. Since #29 part 2 a `condition=Q(...)` becomes the index's `condition` (through the
CheckConstraint translator) and a positional expression one of its `expressions`
([`_translate_index_expression`](@ref)), each only when it translates exactly; since #934 an
`include=` list of fields becomes `include = …`. Every storage parameter, and an expression or
condition outside those whitelists, is refused.

Each entry is judged on its own: one rejected index never takes its siblings with it.
"""
function _parse_meta_indexes(raw::AbstractString, fields_dict::Dict{Symbol, Any},
                             class_label::AbstractString, markers::Vector{String})
  out = Models.Index[]
  single = String[]
  inner = _balanced_group(raw)
  if inner === nothing
    @warn "import: Meta.indexes is not a list or tuple literal; dropped" class=class_label value=_one_line(raw)
    push!(markers, "# PormG: Meta.indexes on '$(class_label)' could not be read — dropped.")
    return out, single
  end

  for element in split_field_options(inner)
    el = String(strip(element))
    isempty(el) && continue

    m = match(_CONSTRAINT_CTOR_RE, el)
    ctor = m === nothing ? "" : String(m.captures[1])
    method = get(_DJANGO_INDEX_METHODS, ctor, nothing)
    if method === nothing
      _drop_index_decl!(markers, class_label, el,
        isempty(ctor) ? "it is not an index constructor" : "$(ctor) has no PormG equivalent")
      continue
    end

    args = _balanced_group(el)
    if args === nothing
      _drop_index_decl!(markers, class_label, el, "its argument list could not be read")
      continue
    end

    kwargs = Dict{String, String}()
    expressions = String[]
    bare = String[]          # the members that are only a field, as `Models.Index(fields = …)` spells it
    reason::Union{String, Nothing} = nothing
    for tok in split_field_options(args)
      t = String(strip(tok))
      isempty(t) && continue
      kv = _split_top_level_assign(t)
      if kv === nothing
        # `Index(Lower("name"), name="x")` — a FUNCTIONAL index (#29 part 2). Translated when the
        # expression is one `_translate_index_expression` reads; anything else would index something
        # else, so the whole index is dropped.
        ex = _translate_index_expression(t, fields_dict)
        if ex isa _QUntranslatable
          reason = "its expression `$(t)` is not translated — $(ex.why); declare it by hand as " *
                   "Models.Index(expressions = …)"
          break
        end
        push!(expressions, ex)
        b = _bare_index_field(t)
        b === nothing || push!(bare, b)
        continue
      end
      k, v = kv
      if !(k in _INDEX_KWARGS)
        reason = "`$(k)=` changes what the index means and PormG cannot express it"
        break
      end
      kwargs[k] = v
    end
    if reason !== nothing
      _drop_index_decl!(markers, class_label, el, reason)
      continue
    end

    # #29 part 2: a partial index's `Q(...)`, through the CheckConstraint translator — the same
    # whitelist, so a condition it cannot read exactly on both engines drops the index.
    condition = nothing
    if haskey(kwargs, "condition")
      condition = try
        _q_expression(kwargs["condition"], fields_dict).sql
      catch e
        e isa _QUntranslatable || rethrow()
        _drop_index_decl!(markers, class_label, el, "its `condition=` is not translated — $(e.why)")
        continue
      end
    end

    # `Index(F("a"), "b", …)` names only fields — a column index, which `fields` translates exactly (and
    # `Models.Index` refuses as expressions). Unless Django itself would refuse the mix below.
    if !isempty(expressions) && length(bare) == length(expressions) &&
       !haskey(kwargs, "fields") && !haskey(kwargs, "opclasses")
      kwargs["fields"] = "[" * join(("\"" * b * "\"" for b in bare), ", ") * "]"
      empty!(expressions)
    end

    # #934: a covering index's payload, `include=["a", "b"]` — field names, resolved like `fields=`
    # but never descending (a payload has no order to sort by).
    include = String[]
    if haskey(kwargs, "include")
      inc_inner = _balanced_group(kwargs["include"])
      if inc_inner === nothing
        _drop_index_decl!(markers, class_label, el, "its `include=` is not a list or tuple literal")
        continue
      end
      inc_names = _clean_constraint_field_names(split_field_options(inc_inner))
      if any(n -> startswith(n, "-"), inc_names)
        _drop_index_decl!(markers, class_label, el, "its `include=` names a descending field")
        continue
      end
      inc = _resolve_index_group(inc_names, fields_dict, class_label, markers, el)
      inc === nothing && continue
      include = inc
    end

    # Django's own rules for the text-holding kinds, which it raises at class definition: an index is
    # over fields or expressions, not both, and a functional, partial or covering one is named.
    iname = haskey(kwargs, "name") ? _meta_string_literal(kwargs["name"]) : nothing
    if !isempty(expressions) || condition !== nothing || !isempty(include)
      if !isempty(expressions) && (haskey(kwargs, "fields") || haskey(kwargs, "opclasses"))
        _drop_index_decl!(markers, class_label, el,
          "it mixes expressions with `$(haskey(kwargs, "fields") ? "fields" : "opclasses")=`, which Django refuses")
        continue
      end
      if iname === nothing
        kind = !isempty(expressions) ? "functional" : condition !== nothing ? "partial" : "covering"
        _drop_index_decl!(markers, class_label, el, "a $(kind) index needs a `name=` string literal")
        continue
      end
      # Django substitutes `%(class)s` / `%(app_label)s` per model, so the live index carries the
      # substituted name and the placeholder text would plan a second index beside it — the rule the
      # CheckConstraint import applies (#768). A derived name is no way out: this index needs its own.
      if occursin("%(", iname)
        _drop_index_decl!(markers, class_label, el, "its name uses a %(…)s placeholder")
        continue
      end
    end
    if !isempty(expressions)
      try
        push!(out, Models.Index(expressions = expressions, condition = condition, name = iname, method = method,
                                include = include))
      catch e
        e isa ModelDefinitionError || rethrow()
        _drop_index_decl!(markers, class_label, el, replace(sprint(showerror, e), "\n" => " "))
      end
      continue
    end

    if !haskey(kwargs, "fields")
      _drop_index_decl!(markers, class_label, el, "it declares no `fields=`")
      continue
    end
    fields_inner = _balanced_group(kwargs["fields"])
    if fields_inner === nothing
      _drop_index_decl!(markers, class_label, el, "its `fields=` is not a list or tuple literal")
      continue
    end

    resolved = _resolve_index_group(
      _clean_constraint_field_names(split_field_options(fields_inner)),
      fields_dict, class_label, markers, el; allow_desc = true)
    resolved === nothing && continue

    # `opclasses=` is a list of string literals, one per field (Django requires it). Anything else —
    # a name bound elsewhere, a computed list — is not a literal this importer can carry.
    opclasses = nothing
    if haskey(kwargs, "opclasses")
      oc_inner = _balanced_group(kwargs["opclasses"])
      ocs = oc_inner === nothing ? nothing :
        Union{String, Nothing}[_meta_string_literal(String(strip(o))) for o in split_field_options(oc_inner)
                               if !isempty(strip(o))]
      if ocs === nothing || any(isnothing, ocs)
        _drop_index_decl!(markers, class_label, el, "its `opclasses=` is not a list of string literals")
        continue
      end
      opclasses = ocs
    end

    if length(resolved) == 1 && method == "btree" && opclasses === nothing && !startswith(resolved[1], "-") &&
       condition === nothing && isempty(include)
      # Django's single-field plain index IS `db_index=True`; translate rather than drop (see the
      # docstring). No marker: nothing was lost. A one-field GIN, DESC, opclass or partial index is a
      # different index and stays a `Models.Index` (#29).
      push!(single, resolved[1])
      continue
    end

    # Django auto-derives a name when `name=` is absent, and a computed one is not a literal we can
    # carry — either way PormG derives `<table>_<cols>_idx`, so this is not a reason to drop.
    if haskey(kwargs, "name") && iname === nothing
      @warn "import: Index name is not a string literal; importing with a derived name" class=class_label value=kwargs["name"]
    end
    try
      push!(out, Models.Index(fields = resolved, name = iname, method = method, opclasses = opclasses,
                              condition = condition, include = include))
    catch e
      # A duplicate-field or empty-name rejection from the constructor: report THIS index and keep
      # the rest, rather than losing every index on the model to one bad entry.
      _drop_index_decl!(markers, class_label, el, replace(sprint(showerror, e), "\n" => " "))
    end
  end
  return out, single
end

"""
    _parse_meta_index_together(raw, fields_dict, class_label, markers) -> (Vector{Index}, Vector{String})

Django's legacy `Meta.index_together = (('a','b'), …)` → the same two collections
[`_parse_meta_indexes`](@ref) returns.

`index_together` is `unique_together`'s non-unique twin — identical literal shape, no names, no
options — so it reuses `_parse_unique_together_groups` outright rather than re-deriving the
flat-vs-grouped distinction a second time.
"""
function _parse_meta_index_together(raw::AbstractString, fields_dict::Dict{Symbol, Any},
                                    class_label::AbstractString, markers::Vector{String})
  out = Models.Index[]
  single = String[]
  inner = _balanced_group(raw)
  if inner === nothing
    @warn "import: Meta.index_together is not a tuple or list literal; dropped" class=class_label value=_one_line(raw)
    push!(markers, "# PormG: Meta.index_together on '$(class_label)' is not a tuple or list " *
                   "literal — dropped.")
    return out, single
  end
  skipped = String[]
  for group in _parse_unique_together_groups(inner, skipped)
    el = "index_together ($(join(group, ", ")))"
    resolved = _resolve_index_group(group, fields_dict, class_label, markers, el)
    resolved === nothing && continue
    if length(resolved) == 1
      push!(single, resolved[1])
      continue
    end
    try
      push!(out, Models.Index(fields = resolved))
    catch e
      # The same per-entry guard `_parse_meta_indexes` carries: report THIS group and keep the rest.
      # `('lap','lap')` is the obvious case, but the realistic one is a group naming BOTH spellings of
      # one foreign key — `('race', 'race_id')` — which `_resolve_django_constraint_field` collapses
      # to the same imported column. Unwrapped, either takes the whole import down.
      _drop_index_decl!(markers, class_label, el, replace(sprint(showerror, e), "\n" => " "))
    end
  end
  for s in skipped
    @warn "import: index_together entry is not a field group; dropped" class=class_label entry=s
    push!(markers, "# PormG: an index_together entry on '$(class_label)' is not a field group — " *
                   "dropped: $(_one_line(s))")
  end
  return out, single
end

# Return the text inside the FIRST balanced (...) or [...] group in `s` (Django allows tuples
# or lists), or nothing. Quote-aware so a paren inside a string literal is ignored.
function _balanced_group(s::AbstractString)::Union{String, Nothing}
  st = _PyScan()
  buf = IOBuffer()
  opened = false

  i = firstindex(s)
  stop = lastindex(s)
  while i <= stop
    c = s[i]
    was_in_string = _in_string(st)
    j = _py_step!(st, s, i)

    if !opened
      # The opening bracket is the first `(` or `[` seen outside a string.
      if !was_in_string && (c == '(' || c == '[')
        opened = true
      end
    elseif !was_in_string && st.depth == 0 && (c == ')' || c == ']' || c == '}')
      return String(take!(buf))
    else
      print(buf, s[i:prevind(s, j)])
    end
    i = j
  end
  return nothing
end

# Strip surrounding quotes/whitespace off each token, dropping empties (e.g. trailing-comma
# artifacts). Both delimiters are handled: since #340 the reader no longer rewrites `'` to `"`,
# so a single-quoted Django source arrives with its own quotes intact.
function _clean_constraint_field_names(tokens)::Vector{String}
  out = String[]
  for t in tokens
    n = strip(replace(String(t), "\"" => "", "'" => ""))
    isempty(n) || push!(out, String(n))
  end
  return out
end

# Split the inner text of a `unique_together` value into column groups. Handles both a flat
# single group `('a','b')` and a tuple/list of groups `(('a','b'),('c','d'))`.
#
# `skipped` collects any token in a grouped list that is not itself a group — Django's
# `(("a","b"), "c")` is malformed, and a bare `"c"` used to be `continue`d without a word.
function _parse_unique_together_groups(inner::AbstractString,
                                       skipped::Vector{String} = String[])::Vector{Vector{String}}
  tokens = split_field_options(inner)
  isempty(tokens) && return Vector{String}[]
  if any(t -> (st = strip(t); startswith(st, "(") || startswith(st, "[")), tokens)
    groups = Vector{String}[]
    for t in tokens
      st = strip(t)
      if !(startswith(st, "(") || startswith(st, "["))
        isempty(st) || push!(skipped, String(st))
        continue
      end
      innerg = _balanced_group(st)
      if innerg === nothing
        push!(skipped, String(st))
        continue
      end
      names = _clean_constraint_field_names(split_field_options(innerg))
      isempty(names) ? push!(skipped, String(st)) : push!(groups, names)
    end
    return groups
  else
    names = _clean_constraint_field_names(tokens)
    return isempty(names) ? Vector{String}[] : [names]
  end
end

# Map a Django field name to the imported PormG field name: FK/OneToOne fields gain an `_id`
# suffix at import (see process_class_fields!), so `item` in Django is `item_id` in PormG.
function _resolve_django_constraint_field(name::AbstractString, fields_dict::Dict{Symbol, Any})::Union{String, Nothing}
  haskey(fields_dict, Symbol(name)) && return String(name)
  haskey(fields_dict, Symbol("$(name)_id")) && return "$(name)_id"
  return nothing
end

# Build PormG UniqueConstraints from a class's `Meta.unique_together`, resolving each declared
# Django field to its imported PormG field name. Unresolvable groups are warned and skipped
# (lenient, matching the importer's philosophy) rather than aborting the whole import.
#
# `raw` is the option's right-hand side, taken straight from `_parse_meta_options` (#341). It used
# to be the Meta block's joined text, matched with `\bunique_together\s*=\s*(.*)`s — a regex whose
# `\b` anchor was there only because there was no real parse to lean on.
function parse_meta_unique_together(raw::AbstractString, fields_dict::Dict{Symbol, Any},
                                    class_label::AbstractString,
                                    markers::Vector{String} = String[])
  inner = _balanced_group(raw)
  if inner === nothing
    # `unique_together = EXTERNAL_KEY` — a name, not a literal. This used to return an empty vector
    # and the composite key vanished without a word, while the SAME shape on `Meta.constraints` was
    # reported. Same loss, same report.
    @warn "import: Meta.unique_together is not a tuple or list literal; dropped" class=class_label value=_one_line(raw)
    push!(markers, "# PormG: Meta.unique_together on '$(class_label)' is not a tuple or list " *
                   "literal — dropped.")
    return Models.UniqueConstraint[]
  end
  constraints = Models.UniqueConstraint[]
  skipped = String[]
  for group in _parse_unique_together_groups(inner, skipped)
    resolved = String[]
    ok = true
    for name in group
      r = _resolve_django_constraint_field(name, fields_dict)
      if r === nothing
        @warn "import: unique_together field matches no imported field; skipping constraint" field=name class=class_label
        # Whitespace collapsed before interpolation, like every other marker: a field name can
        # carry a real newline (a triple-quoted string survives `_py_logical_lines` intact), and a
        # marker that spans two lines breaks the generated module outright. Verified: without this,
        # `unique_together = ("""not\nfound""", "a")` produces a file that will not parse.
        push!(markers, "# PormG: a unique_together group on '$(class_label)' was dropped — field " *
                       "'$(_one_line(name))' matches no imported field: " *
                       "($(_one_line(join(group, ", "))))")
        ok = false
        break
      end
      push!(resolved, r)
    end
    ok && !isempty(resolved) && push!(constraints, Models.UniqueConstraint(fields = resolved))
  end
  for s in skipped
    @warn "import: unique_together entry is not a field group; dropped" class=class_label entry=s
    push!(markers, "# PormG: a unique_together entry on '$(class_label)' is not a field group — " *
                   "dropped: $(_one_line(s))")
  end
  return constraints
end
