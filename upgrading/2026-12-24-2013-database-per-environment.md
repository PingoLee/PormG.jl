## A new `connection.yml` names one database per environment, and `setup` keeps an existing one (#2013)

- **Version**: Unreleased
- **PormG ref**: #2013, `src/Generator.jl` (`create_db_folder_and_yml`), `src/tools.jl` (`setup`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change, for files written from now on. A `connection.yml` you already have is not touched.
  Quotes typed around a password are part of it now.

### What changed

`setup` and `create_db_folder_and_yml` wrote the name they were given into every PostgreSQL block, so a test run used the `dev` database, and
wrote only a `dev` block for SQLite. The file `load(…; scaffold = true)` writes is a PostgreSQL one with no name in it, and does not change.

| for the name `f1` (`f1.sqlite` on SQLite) | `dev` | `test` before → now | `prod` before → now |
|---|---|---|---|
| PostgreSQL, MySQL | `f1` | `f1` → `f1_test` | `f1` → `f1`, or the name given (`prod_database`) |
| SQLite | `f1.sqlite` | no block → `f1_test.sqlite` | no block → `f1_prod.sqlite` |

`setup` also:

- asks for the production database name on PostgreSQL and MySQL, after every question it already asked;
- writes a name in quotes when it holds a space, a `#` or a `:`. YAML read some of those as something else: a file with `:memory:` did not
  load, and `a #b` was read as `a`;
- adds `.sqlite` to a SQLite file name typed without an extension;
- raises `InvalidConfigurationError` before its first question when the folder already has a `connection.yml`. It used to replace the
  file. `create_db_folder_and_yml` called directly still replaces it.

The host, username, password and time zone are written so that the file reads back as the exact text given, by `setup` and by
`create_db_folder_and_yml`. They were written as they were, and YAML read some of them as something else:

| password given | read back before | now |
|---|---|---|
| `0123` | `83` | `0123` |
| `1e3` | `1000.0` | `1e3` |
| `a #b` | `a` | `a #b` |
| `null` | no password | `null` |
| `a: b`, `@x` | the file did not load | `a: b`, `@x` |
| `"0123"`, quotes typed to work around this | `0123` | `"0123"`, quotes included |

A value YAML already read as itself is written as before. Text that is not valid UTF-8 raises `InvalidConfigurationError`.
`setup` still drops the spaces at either end of an answer.

### How to find the calls to migrate

```
grep -rnE "create_db_folder_and_yml|PormG\.setup\(" --include=*.jl .
```

### Migrate your app

```julia
# before: a second run replaced the file
PormG.setup("db")
# after: remove the file first, or edit it
rm(joinpath("db", "connection.yml")); PormG.setup("db")
```

If a script passes a value with YAML quotes or escapes of its own, pass the value alone:

```julia
# before: the quotes kept YAML from reading the password as a number
PormG.Generator.create_db_folder_and_yml(path = "db", database = "f1", username = "f1_user", password = "'0123'")
# after: they would be part of the password
PormG.Generator.create_db_folder_and_yml(path = "db", database = "f1", username = "f1_user", password = "0123")
```

On PostgreSQL and MySQL, create the `test` database (`f1_test`) before the first test run on a new file. An existing file whose `test` block names the `dev`
database is worth the same change by hand.
