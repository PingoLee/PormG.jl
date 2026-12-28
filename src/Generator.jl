module Generator

import PormG
import PormG: MODEL_PATH, PormGSettings, DB_PATH, GENERATED_MODULE_RESERVED_BINDINGS, ModelDefinitionError, InvalidConfigurationError
import OrderedCollections: OrderedDict

"""
  create_db_folder_and_yml(; path::String = DB_PATH, adapter::String = "PostgreSQL", database::String = "", host::String = "", username::String = "", password::String = "", port::Union{Int, String} = 5432, time_zone::String = "UTC", postgres_driver::Union{Nothing, String} = nothing, prod_database::Union{Nothing, String} = nothing)::Nothing

Creates the folder `path` (if it doesn't exist) and writes `connection.yml` in it, with the connection details given, over
any file already there. It has three environment blocks, each with its own database (#2013):

| | `dev` | `test` | `prod` |
|---|---|---|---|
| PostgreSQL, MySQL | `f1` | `f1_test` | `prod_database`, or `f1` |
| SQLite | `f1.sqlite` | `f1_test.sqlite` | `prod_database`, or `f1_prod.sqlite` |

On a server engine the databases are not created, and an empty `database` stays empty in every block. On SQLite an empty one
is `database.sqlite`, and `:memory:` or a `file:` URI is written as it is in the three.

The host, username and password are the exact text given: `load` reads back what was passed, whatever characters it has. A
value is quoted in the file only when YAML would read it as something else (`0123`, `a #b`, `null`). The time zone is always quoted. Quotes inside a
value are part of it, so pass a password without YAML quotes. Text that is not valid UTF-8 is refused.

`postgres_driver` (#1676) writes `postgres_driver: <value>` into each environment block of a PostgreSQL
file; left `nothing`, no key is written and the driver is chosen at load time (`PORMG_POSTGRES_DRIVER`,
then LibPQ). It is refused for any other adapter, and a value `load` would refuse is refused here;
the package's own spelling is written (`"postgres"` → `Postgres`).

`adapter` is `"PostgreSQL"`, `"SQLite"` or `"MySQL"`, in any case, and is written in that spelling. `port` is a whole number from 1 to
65535, or the same as text; `""` leaves the driver's default, and PostgreSQL also takes the list libpq reads with several hosts
(`"5432,5433"`). SQLite's is not written, and not checked. Anything else raises `InvalidConfigurationError` before
anything is written. A new file is readable by its owner only (mode `600`) where the system has file modes; the mode of a file
already there is left as it is.
"""
function create_db_folder_and_yml(;
    path::String = DB_PATH, 
    adapter::String = "PostgreSQL", 
    database::String = "",
    host::String = "",
    username::String = "",
    password::String = "",
    port::Union{Int, String} = 5432,
    time_zone::String = "UTC",
    postgres_driver::Union{Nothing, String} = nothing,
    prod_database::Union{Nothing, String} = nothing,
    _new_file::Bool = false   # `setup`'s: a file that appeared since its first check is refused, not replaced
)::Nothing
    # The names `load` reads, whatever the case typed: any other was written as it was, and `load` refused the file.
    adapter = _adapter_name(adapter)
    port_text = _port_text(port, _ADAPTER_PORTS[adapter])
    port_text === nothing && throw(InvalidConfigurationError(
        "create_db_folder_and_yml: `port` must be a whole number from 1 to 65535 (for PostgreSQL, also a list of them, one per host)."))
    # #1676: the driver key belongs to a PostgreSQL environment block; refused before anything is
    # written rather than dropped, so a caller never gets a file that silently ignores its choice.
    if postgres_driver !== nothing && lowercase(adapter) != "postgresql"
        throw(InvalidConfigurationError(
            "create_db_folder_and_yml: `postgres_driver` picks the driver of a PostgreSQL adapter; " *
            "remove it for a non-PostgreSQL adapter."))
    end
    # Written only when given, so a file without it is byte-identical to one written before #1676. A
    # given value is checked by the resolver `load` uses — refused here rather than at the first `load`
    # — and written in its canonical spelling. An empty one is refused first: the resolver would read
    # PORMG_POSTGRES_DRIVER for it, and write the shell's choice into the file.
    driver_line = ""
    if postgres_driver !== nothing
        isempty(strip(postgres_driver)) && throw(InvalidConfigurationError(
            "create_db_folder_and_yml: `postgres_driver` is empty; pass \"LibPQ\" or \"Postgres\", " *
            "or leave it `nothing` to write no key."))
        driver = PormG.Configuration._resolve_postgres_driver(postgres_driver; source = "create_db_folder_and_yml")
        driver_line = "  postgres_driver: $(PormG._PG_DRIVER_PACKAGES[driver])\n"
    end
    # YAML can write any text but this one, so it is refused before anything is written. The setting is named, never the value.
    for (setting, value) in (("database", database), ("prod_database", something(prod_database, "")), ("host", host),
                             ("username", username), ("password", password), ("time_zone", time_zone))
        isvalid(value) || throw(InvalidConfigurationError(
            "create_db_folder_and_yml: `$(setting)` is not valid UTF-8 text, so connection.yml cannot hold it."))
    end
    db_folder = joinpath(path)
    if !isdir(db_folder)
        mkpath(db_folder)
    end
    yml_file = joinpath(db_folder, "connection.yml")
    databases = _environment_databases(adapter, database, prod_database)
    server_lines = lowercase(adapter) == "sqlite" ? "" :
                   string("  host: ", _yaml_text(host), "\n  username: ", _yaml_text(username), "\n  password: ", _yaml_text(password),
                          "\n  port: ", port_text, "\n", driver_line)
    block(env::String, name::String) = """
$env:
  adapter: $adapter
  database: $(_yaml_name(name))
$(server_lines)  config:
    change_db: true
    change_data: true
    time_zone: $(_yaml_quoted(time_zone))
"""
    # We overwrite if we are specifically calling this with details,
    # but the fail-forward in Configuration.jl checks if it exists first, and `setup` refuses an existing file.
    _write_private(yml_file, string("default_env: dev\n\n", block("dev", databases.dev), "\n", block("prod", databases.prod), "\n",
                                    block("test", databases.test)); new = _new_file)
    nothing
end

# The file holds a password, so a new one is created with mode 600: the mode is given to the `open` that creates it, so there is
# no moment at which others can read it. An existing file keeps its own mode (the system ignores the argument then). Windows has
# no such mode; libuv maps it to "writable".
# `new` refuses a file that exists, in the same step that creates it.
function _write_private(file::String, text::String; new::Bool = false)::Nothing
    fs = Base.Filesystem
    io = try
        fs.open(file, fs.JL_O_WRONLY | fs.JL_O_CREAT | (new ? fs.JL_O_EXCL : fs.JL_O_TRUNC), 0o600)
    catch e
        (new && e isa Base.IOError && e.code == Base.UV_EEXIST) || rethrow()
        throw(InvalidConfigurationError("$(file) already exists, and `setup` does not change it."))
    end
    try
        write(io, text)
    finally
        close(io)
    end
    return nothing
end

# The adapters `load` reads, as it spells them, and what each one's `port:` is: `:list`, one port or several, one per host (libpq);
# `:one`; or `:none`, for an engine with no server, whose port is not written. One row per engine, so a new one decides here.
const _ADAPTER_PORTS = Dict{String, Symbol}("PostgreSQL" => :list, "MySQL" => :one, "SQLite" => :none)

# The adapter as `load` spells it. The value is not echoed (#1691).
function _adapter_name(adapter::String)::String
    for name in keys(_ADAPTER_PORTS)
        lowercase(adapter) == lowercase(name) && return name
    end
    throw(InvalidConfigurationError(
        "create_db_folder_and_yml: unsupported `adapter`; expected \"PostgreSQL\", \"SQLite\" or \"MySQL\"."))
end

# The port as the file holds it, or `nothing` for what is not one. An empty one stays empty: `load` leaves it out, and the driver's
# default applies. PostgreSQL's may be a list, one port per host (libpq). ASCII digits only (#1898), written without leading zeros:
# YAML reads `0123` as another number.
function _port_text(port::Int, rule::Symbol)::Union{Nothing, String}
    rule === :none && return ""
    return 1 <= port <= 65535 ? string(port) : nothing
end
function _port_text(port::String, rule::Symbol)::Union{Nothing, String}
    rule === :none && return ""
    text = String(strip(port))
    isempty(text) && return ""
    items = rule === :list ? strip.(split(text, ',')) : [text]
    ports = String[]
    for item in items
        occursin(r"^[0-9]{1,5}\z", item) || return nothing
        checked = _port_text(parse(Int, item), rule)
        checked === nothing && return nothing
        push!(ports, checked)
    end
    return join(ports, ',')
end

# The database each environment block names (#2013), from the one `dev` gets. They were one database on a server engine, so a
# test run could empty `dev`'s; SQLite had no `prod` or `test` block at all.
#   - A server engine: `test` is `<name>_test`; `prod` is `prod_database`, or `dev`'s name. With no name to derive from, the
#     blocks stay empty, never `_test`.
#   - SQLite: `f1.sqlite`, `f1_test.sqlite`, `f1_prod.sqlite`. `:memory:` and a `file:` URI are SQLite's own spellings, not
#     file names, and are the same in the three blocks.
function _environment_databases(adapter::String, database::String, prod_database::Union{Nothing, String})
    given = prod_database === nothing || isempty(_bare_name(prod_database)) ? nothing : _bare_name(prod_database)
    database = _bare_name(database)
    if lowercase(adapter) == "sqlite"
        dev = isempty(database) ? "database.sqlite" : database
        PormG.Configuration._is_sqlite_nonpath(dev) && return (dev = dev, prod = something(given, dev), test = dev)
        stem, ext = splitext(dev)
        return (dev = dev, prod = something(given, stem * "_prod" * ext), test = stem * "_test" * ext)
    end
    test = isempty(database) ? "" : database * "_test"
    return (dev = database, prod = something(given, database), test = test)
end

# A name typed as YAML would need it, `"f1"` or `'f1'`, is the name inside the quotes: a suffix goes there, not after them.
function _bare_name(name::String)::String
    name = String(strip(name))
    quoted = length(name) >= 2 && first(name) == last(name) && first(name) in ('"', '\'')
    quoted || return name
    inner = String(strip(chop(name; head = 1, tail = 1)))
    # The two escapes handled: a doubled `'` in single quotes, a doubled backslash in double ones.
    return first(name) == '\'' ? replace(inner, "''" => "'") : replace(inner, "\\\\" => "\\")
end

# The name as a YAML scalar that reads back as itself. A plain one is written as it is; quoted are `:memory:`, which YAML reads
# as a mapping, a name with a space or a `#`, digits alone, and a word YAML has another meaning for.
function _yaml_name(name::String)::String
    plain = isempty(name) || (occursin(r"^[A-Za-z_./\\][A-Za-z0-9_./\\-]*\z", name) && !occursin(r"^\.[0-9]", name) &&
                              !(lowercase(name) in ("true", "false", "null", "yes", "no", "on", "off", "y", "n", ".", ".inf", ".nan")))
    return plain ? name : _yaml_quoted(name)
end

# A host, user or password as a YAML scalar that reads back as itself: plain when `load`'s own reader gives the plain
# spelling back, so an ordinary value is written as it always was (`10.0.0.5`, `f1-db.example.com`), and quoted otherwise
# (`0123` read back as 83, `a #b` as `a`). An empty one stays empty.
_yaml_text(value::String)::String = isempty(value) || _yaml_reads_plain(value) ? value : _yaml_quoted(value)

function _yaml_reads_plain(value::String)::Bool
    any(_yaml_needs_escape, value) && return false
    # Never a plain scalar: an indicator first, `: `, ` #`, or a space at an end. Answered here because the reader does not
    # return from some of them (`{-`, `[-`).
    occursin(r"^[\[\]{},#&*!|>'\"%@`]|^[-?:](?: |\z)|: |:\z| #|^ | \z", value) && return false
    try
        block = PormG.YAML.load(string("dev:\n  value: ", value, "\n  next: 1\n"))
        return isequal(block, Dict("dev" => Dict("value" => value, "next" => 1)))
    catch e
        # Whatever the reader raises (a date with a 13th month, on some versions), the answer is to quote the value.
        e isa InterruptException && rethrow()
        return false
    end
end

# Single quotes, in which only `'` is special. A control character or a line break, which YAML folds into a space there, needs
# double quotes and an escape. So does a value that starts with `'`: YAML.jl 0.4.7 takes the `''` after the opening quote as the end.
function _yaml_quoted(value::String)::String
    any(_yaml_needs_escape, value) || startswith(value, '\'') || return string('\'', replace(value, "'" => "''"), '\'')
    io = IOBuffer()
    print(io, '"')
    for c in value
        if c == '"' || c == '\\'
            print(io, '\\', c)
        elseif _yaml_needs_escape(c)
            print(io, "\\u", string(UInt32(c); base = 16, pad = 4))
        else
            print(io, c)
        end
    end
    print(io, '"')
    return String(take!(io))
end
_yaml_needs_escape(c::Char)::Bool = iscntrl(c) || c in ('\u2028', '\u2029', '\ufeff')

# The bindings the rendered models assign, in file order — parsed back from the text the file is
# written from, with the one parser registration uses (#1602). A commented-out model (#134) is a
# comment and is not listed.
_rendered_model_bindings(Instructions::Vector)::Vector{Symbol} =
  PormG.Models._declared_model_bindings(Meta.parseall(join(string.(Instructions), "\n")))

# `Models.@models A B C` on one line when it fits in 100 columns, else the parenthesized form, wrapped.
function _model_set_line(bindings::Vector{Symbol})::String
  one = rstrip("Models.@models " * join(bindings, " "))
  length(one) <= 100 && return one
  lines = String[]
  cur = "  "
  for b in bindings
    piece = string(b, ",")
    if length(cur) + length(piece) + 1 > 100 && cur != "  "
      push!(lines, rstrip(cur))
      cur = "  "
    end
    cur *= (cur == "  " ? "" : " ") * piece
  end
  push!(lines, rstrip(cur))
  return "Models.@models(\n" * join(lines, "\n") * "\n)"
end

function generate_models_from_db(file::String, Instructions::Vector{Any}, settings::PormGSettings; path::String = MODEL_PATH) :: Nothing

  # #338: built from the same list Model_to_str's caller seeds its binding-collision `taken` set
  # with, so the boilerplate this file actually imports and the collision guard can never drift.
  reserved_import = join(filter(!=("Models"), GENERATED_MODULE_RESERVED_BINDINGS), ", ")
  module_name = _models_module_name(file)   # #1486: before `open`, so a refused name writes nothing

  open(joinpath(path, file), "w") do f
    write(f, """module $(module_name)\n
    import PormG.Models
    import PormG.Models: $(reserved_import)

    """)
    for table in Instructions
      write(f, "$(table)\n\n")
    end
    # #1602: the model set, read by `set_models` instead of a scan of the module's names, so the file
    # registers the same way through `include` + `set_models` as through `@import_models`.
    write(f, _model_set_line(_rendered_model_bindings(Instructions)), "\n")
    write(f, "end\n")
  end

  nothing
end

# #710: every string written into a plan file is a Julia LITERAL, and identifiers reach those
# strings from the live catalog (an undeclared table or index name, an FK or composite-constraint
# name). Written unescaped, `$(…)` in such a name was interpolated — executed — when the plan was
# loaded, and a lone `$`, a `\` or a `"""` (a `default = "R$ 0,00"`) made the file unparseable.
#
# SQL keeps the readable `"""…"""` form, so a plan still reviews as SQL: `\` and `$` are escaped
# everywhere, a `"` only where it could close the literal (followed by another `"`, or last), and a
# control character other than newline/tab by its escape (a raw CR would be normalized away by the
# parser). The triple-quoted form still has two rewrites of its own — dedent and a dropped leading
# newline — so the literal is re-parsed and must reproduce `s` exactly, or `repr` is used instead.
# The fallback is what makes the guarantee unconditional: every literal written round-trips.
function _plan_str_literal(s::AbstractString)::String
  str = String(s)
  chars = collect(str)
  io = IOBuffer()
  write(io, "\"\"\"")
  for (i, c) in enumerate(chars)
    if c == '\\'
      write(io, "\\\\")
    elseif c == '$'
      write(io, "\\\$")
    elseif c == '"' && (i == length(chars) || chars[i + 1] == '"')
      write(io, "\\\"")
    elseif c == '\n' || c == '\t'
      write(io, c)
    elseif isvalid(c) && iscntrl(c)
      write(io, escape_string(string(c)))
    else
      write(io, c)
    end
  end
  write(io, "\"\"\"")
  lit = String(take!(io))
  return Meta.parse(lit; raise = false) == str ? lit : repr(str)
end

function dict_to_jl_str(d::OrderedDict{String, String})::String
  entries = String[]
  for (k, v) in d
    # `repr` escapes `$`, `\`, `"` and control characters; a plain label is written unchanged (#710).
    push!(entries, "\n$(repr(String(k))) =>\n $(_plan_str_literal(v))")
  end

  return "OrderedDict{String, String}(" * join(entries, ",\n ") * ")"
end

# A migration-plan key rendered as a Julia binding (#394). Plain when the physical table name is
# already a legal identifier — which keeps every existing plan file byte-identical — and Julia's
# `var"..."` raw-identifier form otherwise. `var"..."` is a RAW string: a `$` in it is never
# interpolated, and only a quote (or backslashes right before one) could end it early, which the
# escapes below prevent. Doubling every backslash means the parsed symbol can differ from the table
# name (`a\b` binds `a\\b`). That is harmless: the name is only used to order the entries.
# Can this name be written as a BARE Julia binding? `Base.isidentifier` is necessary but not
# sufficient: it accepts reserved words (`end`, `function`) that are a `ParseError` in assignment
# position, and all-underscore names that parse and then discard. Parsing the assignment itself is
# the only exact test, and it runs once per table during `makemigrations` (#394).
function _plan_binds_bare(name::AbstractString)::Bool
  Base.isidentifier(name) || return false
  all(==('_'), name) && return false
  ex = Meta.parse(string(name, " = 1"); raise = false)
  return ex isa Expr && ex.head === :(=) && ex.args[1] === Symbol(name)
end

# #1486: a generated models file is `module <stem> … end`, the stem being the file name without
# `.jl`. A stem that is not a bare binding wrote a file that could not be loaded (`f1-models.jl`
# parsed as `module f1` with `-models` for a body, `1975.jl` was a TypeError, `module.jl` a
# ParseError), and the error surfaced only at `include`, far from where the name was chosen. Both
# writers derive the name here, so the two derivations cannot drift. `splitext`, not
# `replace(…, ".jl" => "")`, which also removed a `.jl` in the middle of the name. NFC first: the
# parser normalizes an identifier to NFC and `Symbol` does not, so a decomposed `é` (a name listed
# by an older macOS filesystem) would fail `_plan_binds_bare`'s comparison although it loads.
function _models_module_name(filename::AbstractString)::String
  stem = Base.Unicode.normalize(first(splitext(basename(String(filename)))), :NFC)
  # A module named after a binding the file imports shadows it: `Models.jl` cannot reach
  # `Models.IDField`, and `CASCADE.jl` hands the module itself to `on_delete`.
  if stem in GENERATED_MODULE_RESERVED_BINDINGS
    throw(ModelDefinitionError(
      "Cannot write the models file \"$(filename)\": its module is named after the file, and " *
      "\"$(stem)\" is a name the file imports from `PormG.Models`, so the module would hide it. " *
      "Use another name, for example \"f1_models.jl\"."))
  end
  _plan_binds_bare(stem) && return stem
  throw(ModelDefinitionError(
    "Cannot write the models file \"$(filename)\": its module is named after the file, and " *
    "\"$(stem)\" is not a Julia identifier, so the file could not be loaded. Use a name made of " *
    "letters, digits and underscores that does not start with a digit and is not a Julia keyword, " *
    "for example \"f1_models.jl\"."))
end

function _plan_binding(key)::String
  name = String(key)
  _plan_binds_bare(name) && return name
  # An ALL-UNDERSCORE name (`_`, `___`) is the one case `var"..."` cannot rescue: Julia treats it as
  # a DISCARD at any spelling, so the entry would parse and then hold nothing: the plan reader
  # rejects that binding (before #710 the table's migration was silently skipped). Prefixing is
  # safe because the binding name is used only to ORDER the entries
  # (`Migrations._read_migration_plan`, as the `include`-based reader before it did). The
  # `# table:` comment above each entry carries the real name for a human reading the plan.
  stem = all(==('_'), name) ? "pormg_plan_" * name : name
  return "var\"" * replace(replace(stem, "\\" => "\\\\"), "\"" => "\\\"") * "\""
end

# #710: two DISTINCT table names can still parse to one binding. The parser normalizes the name
# inside `var"..."`: a raw CR becomes LF, a decomposed `é` becomes the composed one, and `µ` (micro
# sign) becomes `μ`. Separately, `_` is written as `pormg_plan__`. The plan reader refuses a name
# bound twice, because under `include` the second silently replaced the first. So a colliding
# plan could never be applied, and regenerating it would collide again. Suffix the later name
# instead: the binding only orders the entries, and the `# table:` comment keeps the real name.
function _plan_unique_binding(key, used::Set{Symbol})::String
  n = 1
  while true
    binding = _plan_binding(n == 1 ? String(key) : string(key, "__pormg_", n))
    bound = Meta.parse(string(binding, " = 1")).args[1]::Symbol
    bound in used || (push!(used, bound); return binding)
    n += 1
  end
end

function generate_migration_plan(file::String, migration_plan::OrderedDict{Symbol,OrderedDict{String,String}}, path::String;
                                 models_file::Union{String, Nothing} = nothing,
                                 models_file_sha256::Union{String, Nothing} = nothing,
                                 lossy_alters = (),
                                 schema_tables = nothing) :: Nothing
  open(joinpath(path, file), "w") do f
      module_name = replace(basename(file), ".jl" => "")
      # Stamp the frozen on-disk format version (issue #32) as an inert comment header rather than a
      # `const`: the plan is parsed as data, never included (#710), and `Migrations._read_migration_plan`
      # refuses any statement but `import`/`using` lines and `OrderedDict` bindings. A line-scan
      # (`^# pormg-migration-format: (\\d+)\\r?$`, CRLF-tolerant) finds it without parsing the file, so a
      # future engine can tell a format whose shape the v1 reader would refuse; today only the tests
      # read it (see docs: Migrations → Format Stability). The authoritative record is the
      # pormg_migrations.format_version column; this comment is the on-disk annotation.
      fmt_version = PormG.Migrations.MIGRATION_FORMAT_VERSION
      # #736: the models file the plan was diffed against, and its digest, only when it is not the
      # connection's own — so a default plan stays byte-identical. Below the format marker, which
      # must stay the line right under `module`. The digest is hex, so it needs no escaping.
      models_header = models_file === nothing ? "" :
        string(PormG.Migrations.MODELS_FILE_HEADER, escape_string(models_file), "\n",
               models_file_sha256 === nothing ? "" :
                 string(PormG.Migrations.MODELS_SHA256_HEADER, models_file_sha256, "\n"))
      # #803: one line per lossy column change, after the models-file lines. Untyped because this
      # module is included before `Migrations` defines `LossyAlter`; a plan without any stays
      # byte-identical. The line escapes its own values (`_lossy_alter_header`).
      for finding in lossy_alters
        models_header *= string(PormG.Migrations._lossy_alter_header(finding), "\n")
      end
      # #739: the schema the plan was diffed against, one line per table, after the lossy lines.
      # `nothing` — every direct call that does not pass it — keeps the plan byte-identical.
      if schema_tables !== nothing
        for (table, fingerprint) in schema_tables
          models_header *= string(PormG.Migrations._schema_table_header(table, fingerprint), "\n")
        end
      end
      write(f, """
          module $module_name
          # pormg-migration-format: $fmt_version
          $(models_header)
          import PormG.Migrations
          import OrderedCollections: OrderedDict

          """)
      used_bindings = Set{Symbol}()
      for (key, value) in migration_plan
        # #710: `escape_string`, so a newline in a table name cannot end the comment and start a
        # line of code. A plain name is written unchanged.
        write(f, "# table: $(escape_string(String(key)))\n")
        # #394: `key` is a PHYSICAL table name and is written here as a Julia BINDING, so a name
        # that is not a legal Julia identifier — a space, a leading digit, a quote: exactly the
        # spellings `db_table` exists to carry — produced a plan file that could not be PARSED.
        # `makemigrations` succeeded and `migrate` then died on its own output. `var"..."` is
        # Julia's raw-identifier syntax and accepts any string — raw, so a `$` in it is never
        # interpolated; `Migrations._read_migration_plan` reads the binding back only to order it.
        write(f, "$(_plan_unique_binding(key, used_bindings)) = $(dict_to_jl_str(value))\n\n")
      end

      write(f, "end\n")
  end

  nothing
end

"""
    create_models_jl(path::String, filename::String = "models.jl")::Nothing

Creates a boilerplate models file in the specified configuration folder with a matching module name.
The file name without `.jl` becomes that module's name, so it must be a Julia identifier
(`f1_models.jl`, not `f1-models.jl`, `1975.jl` or `module.jl`) and not a name the file imports
(`Models.jl`, `CASCADE.jl`); otherwise the call raises
[`ModelDefinitionError`](@ref PormG.ModelDefinitionError) and writes nothing. A file that already
exists is left as it is.
"""
function create_models_jl(path::String, filename::String = "models.jl")::Nothing
    models_file = joinpath(path, filename)

    # Don't overwrite if it already exists. A file already there is the user's: it can declare any
    # module and load with `@import_models … as`, so its name is not checked (#1486).
    if isfile(models_file)
        return nothing
    end
    module_name = _models_module_name(filename)

    reserved_import = join(filter(!=("Models"), GENERATED_MODULE_RESERVED_BINDINGS), ", ")

    open(models_file, "w") do f
        write(f, """
module $module_name

import PormG.Models
import PormG.Models: $(reserved_import)

# Define your models here
# Example:
# Driver::Models.ModelType = Models.Model("drivers",
#     id        = Models.IDField(),
#     forename  = Models.CharField(max_length=255),
#     surname   = Models.CharField(max_length=255),
# )

# End the module with `Models.@models Driver …`, naming every model binding (#1602): `set_models`
# reads that list. `@import_models` adds it when the file does not.

end
""")
    end
    nothing
end


  
end