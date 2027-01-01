# #1129 item 2 — the ENGINE FACTS the migration code branches on.
#
# The migrations twin of `src/querybuilder/engine_facts.jl`, and the same contract: each thing a
# branch used to decide for two engines at once (`conn isa PormGSQLite ? A : B`) is a function with
# one method per engine and **no `::PormGBackend` fallback**, so a new backend (MySQL, #1130) gets a
# `MethodError` naming the fact it must decide instead of SQLite's table rebuild or PostgreSQL's
# `ALTER`. `test/unit/test_engine_facts.jl` reads this file as part of its registry.
#
# Not here: optional features (`_supports`, the capability table), SQL spelling (`Dialect`), and the
# SQLite `ADD COLUMN` limits in `_add_new_field`, which are reviewed one-engine quirks whose other arm
# is the plain `ADD COLUMN` every engine has.

# A schema change the engine cannot make with `ALTER TABLE` — a column retype, a constraint drop, a
# CHECK, a foreign key — is made by rebuilding the table from the declared model (SQLite's
# twelve-step procedure, `Dialect.rebuild_table`). PostgreSQL alters in place, so its plans carry
# per-slot `ALTER` statements and named constraint DDL instead.
_rebuilds_table(::PormGPostgres) = false
_rebuilds_table(::PormGSQLite) = true
# MySQL alters in place (`ALTER TABLE … MODIFY COLUMN`, named constraints), as PostgreSQL does (#1130).
_rebuilds_table(::PormGMySQL) = false

# An index the declaration matches but PormG did not create is ADOPTED by stamping PormG's marker in
# its comment (#29). SQLite has no comment on an index to stamp.
_adopts_indexes(::PormGPostgres) = true
_adopts_indexes(::PormGSQLite) = false
# MySQL has an index COMMENT, and PormG writes its marker there on an advanced index it creates (#1130),
# but cannot change it in place: stamping one would re-create the index. A hand-made index of an advanced
# declaration's shape stays unowned, as on SQLite, and one whose text MySQL re-printed matches none.
_adopts_indexes(::PormGMySQL) = false

# A renamed model-level index is renamed in place. SQLite has no `ALTER INDEX … RENAME`, so the index
# is dropped and re-created under its new name.
_can_rename_index(::PormGPostgres) = true
_can_rename_index(::PormGSQLite) = false
# MySQL renames in place (`ALTER TABLE … RENAME INDEX`, `Dialect.rename_index`).
_can_rename_index(::PormGMySQL) = true

# The key a model-level index name is unique under, as the catalog stores it: PostgreSQL truncates at
# 63 bytes and compares exactly (PormG quotes every name); SQLite keeps the name and compares it
# case-insensitively.
_composite_name_key(conn::PormGPostgres, name::String)::String = _catalog_index_name(conn, name)
_composite_name_key(conn::PormGSQLite, name::String)::String = lowercase(_catalog_index_name(conn, name))
# MySQL keeps the name (one longer than 64 characters is error 1059) and compares index names
# case-insensitively.
_composite_name_key(conn::PormGMySQL, name::String)::String = lowercase(_catalog_index_name(conn, name))

# A double-quoted name in declared SQL text (a `CheckConstraint` condition, an `Index` or
# `UniqueConstraint` expression) is an identifier — the column — rather than a string literal. MySQL's
# session `sql_mode` has no `ANSI_QUOTES`, so `"laps" >= 0` there compares the text `'laps'`, and the
# planner refuses it (#1368, `_refuse_double_quoted_names`).
_double_quote_is_identifier(::PormGPostgres) = true
_double_quote_is_identifier(::PormGSQLite) = true
_double_quote_is_identifier(::PormGMySQL) = false

# The built-in ignore list a connection reads the schema with (`_backend_ignore_tables` adds the
# `unignore_defaults:` entries on top).
_builtin_ignore_tables(::PormGPostgres)::Vector{String} = postgres_ignore_table
_builtin_ignore_tables(::PormGSQLite)::Vector{String} = sqlite_ignore_schema
_builtin_ignore_tables(::PormGMySQL)::Vector{String} = mysql_ignore_table
# … and that list's name, as a refusal names it (#805).
_builtin_ignore_tables_name(::PormGPostgres) = "postgres_ignore_table"
_builtin_ignore_tables_name(::PormGSQLite) = "sqlite_ignore_schema"
_builtin_ignore_tables_name(::PormGMySQL) = "mysql_ignore_table"

# A retype between two types with no implicit cast needs `USING` — the column holds the OLD type until
# it runs, so a CHECK count against it would compare the wrong type (#828). SQLite's rebuild copies
# values through the new column's affinity, so nothing is castless there.
_no_implicit_cast(::PormGPostgres, old::CanonicalType, new::CanonicalType)::Bool = _pg_no_implicit_cast(old, new)
_no_implicit_cast(::PormGSQLite, ::CanonicalType, ::CanonicalType)::Bool = false
# MySQL's `MODIFY COLUMN` converts between any two of the types PormG writes, and a value that does not
# convert or fit fails the row under strict mode (measured on 8.4), which the row pre-checks count. The
# pairs it converts by a rule that changes every value (a DATE into a TIME is midnight, into a number its
# digits) are refused as castless, the pairs PostgreSQL has no cast for (`_mysql_no_implicit_cast`).
_no_implicit_cast(::PormGMySQL, old::CanonicalType, new::CanonicalType)::Bool = _mysql_no_implicit_cast(old, new)

# A retype drops an expression default the model does not declare, which nothing puts back (#828):
# PostgreSQL's `alter_field` drops the default before a `USING` clause, which could not cast it. SQLite's
# rebuild has no `USING`. MySQL's MODIFY restates the column, and across a retype PormG does not carry the
# default over (it may not suit the new type); without a retype it is restated (`Dialect.alter_field`).
_retype_drops_default(::PormGPostgres, old::CanonicalType, new::CanonicalType)::Bool = _pg_retype_has_using(old, new)
_retype_drops_default(::PormGSQLite, ::CanonicalType, ::CanonicalType)::Bool = false
_retype_drops_default(::PormGMySQL, ::CanonicalType, ::CanonicalType)::Bool = true

# `DROP COLUMN` takes every index that includes the column: PostgreSQL drops it, SQLite's rebuild leaves
# it out. MySQL narrows such an index to the columns that remain (measured on 8.4), so the planner drops
# it first.
_drop_column_drops_its_indexes(::PormGPostgres) = true
_drop_column_drops_its_indexes(::PormGSQLite) = true
_drop_column_drops_its_indexes(::PormGMySQL) = false

# A lengthless TEXT primary key is what `UUIDField(primary_key = true)` renders, so `inspectdb` emits
# that. On PostgreSQL a uuid key renders `uuid`, and a bare `text` key has no declaration.
_text_key_is_uuid(::PormGPostgres) = false
_text_key_is_uuid(::PormGSQLite) = true
# MySQL (#1130 phase 4c): a uuid key renders `CHAR(36)`, which reads as a uuid key, and a `LONGTEXT` key takes
# no index without a prefix.
_text_key_is_uuid(::PormGMySQL) = false

# `inspectdb`: whether a 64-bit integer column, whose declared type is `raw`, is a `BigIntegerField`. Always on
# PostgreSQL. SQLite stores every integer in 64 bits, so there the word the table was created with decides: `BIGINT`
# (as in Django's `inspectdb`) and its alias `INT8` ask for the wide field, `INTEGER` and `INT` for the plain one.
# PormG renders both fields as `INTEGER` on SQLite and `parse_canonical_type` reads the four words as one type (#503), so this
# choice never reaches the diff.
_declares_bigint(::PormGPostgres, raw::String)::Bool = true
_declares_bigint(::PormGSQLite, raw::String)::Bool = first(_split_rendered_type(raw)) in ("bigint", "int8")
# MySQL renders `BigIntegerField` as `BIGINT` and `IntegerField` as `INT`, as PostgreSQL does.
_declares_bigint(::PormGMySQL, raw::String)::Bool = true

# `inspectdb`: a timestamp without a time zone is declared as one (`type = "TIMESTAMP"`). SQLite stores
# both as text, so it emits the default `DateTimeField`.
_declares_naive_timestamp(::PormGPostgres) = true
_declares_naive_timestamp(::PormGSQLite) = false
# MySQL renders every `DateTimeField` as `DATETIME(3)`, whatever its `type`, so it emits the default one.
_declares_naive_timestamp(::PormGMySQL) = false

# The lossy pre-check for a new primary key counts NULLs as well as duplicates: PostgreSQL's primary
# key implies NOT NULL. SQLite's non-`INTEGER` primary key accepts NULL and its `INTEGER PRIMARY KEY`
# fills one with a rowid, so there a NULL fails only through NOT NULL, `:set_not_null`'s finding.
_pk_precheck_counts_nulls(::PormGPostgres) = true
_pk_precheck_counts_nulls(::PormGSQLite) = false
# MySQL makes a primary key's columns NOT NULL, as PostgreSQL does.
_pk_precheck_counts_nulls(::PormGMySQL) = true

# The pre-check predicate for a value that would violate a `>= 0` CHECK. SQLite's rebuild copies a
# text `'-5'` into an INTEGER-affinity column as `-5`, so it compares the number the text becomes.
_negative_value_predicate(::PormGPostgres, col::AbstractString)::String = "$col < 0"
_negative_value_predicate(::PormGSQLite, col::AbstractString)::String = "CAST($col AS REAL) < 0"
# MySQL compares a text value with a number by the number it reads (`'-5' < 0`), as the retype would.
_negative_value_predicate(::PormGMySQL, col::AbstractString)::String = "$col < 0"

# The pre-check predicate for a value longer, in bytes, than the bound placeholder `ph`.
_byte_length_predicate(::PormGPostgres, col::AbstractString, ph::AbstractString)::String =
  "octet_length($col) > $(ph)::integer"
_byte_length_predicate(::PormGSQLite, col::AbstractString, ph::AbstractString)::String =
  "length(CAST($col AS BLOB)) > $(ph)"
# MySQL's `LENGTH` counts bytes (`CHAR_LENGTH` counts characters), of any value.
_byte_length_predicate(::PormGMySQL, col::AbstractString, ph::AbstractString)::String = "LENGTH($col) > $(ph)"

# #2081: a key column that was a number and becomes text may hold numbers the engine made of text. SQLite's INTEGER affinity
# stored "007" as 7; a server refused the text, so its column holds only numbers that were written as numbers.
_key_text_was_numbered(::PormGPostgres, ::CanonicalType, ::CanonicalType)::Bool = false
_key_text_was_numbered(::PormGSQLite, old::CanonicalType, new::CanonicalType)::Bool = old isa _NumericType && new isa _TextType
_key_text_was_numbered(::PormGMySQL, ::CanonicalType, ::CanonicalType)::Bool = false

# … and the child's value as an orphan count compares it with the parent: on SQLite the text the rebuilt column will hold, since
# an INTEGER column against a text one compares as numbers, and 7 would find "007".
_key_after_retype(::PormGPostgres, f, column::String)::String = column
_key_after_retype(conn::PormGSQLite, f, column::String)::String =
  f.old_type != f.new_type && _key_text_was_numbered(conn, parse_canonical_type(f.old_type, conn), parse_canonical_type(f.new_type, conn)) ?
    "CAST($column AS TEXT)" : column
_key_after_retype(::PormGMySQL, f, column::String)::String = column

# A column name means the same column in any letter case, so a constraint may spell its parent's column otherwise than the table does:
# `REFERENCES driver(driverid)` over `driverId` is no change to plan.
_column_names_ignore_case(::PormGPostgres)::Bool = false
_column_names_ignore_case(::PormGSQLite)::Bool = true
_column_names_ignore_case(::PormGMySQL)::Bool = true
