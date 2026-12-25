## A new `connection.yml` names one database per environment, and `setup` keeps an existing one (#2013)

- **Version**: Unreleased
- **PormG ref**: #2013, `src/Generator.jl` (`create_db_folder_and_yml`), `src/tools.jl` (`setup`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change, for files written from now on. A `connection.yml` you already have is not touched.

### What changed

`setup` and `create_db_folder_and_yml` wrote the name they were given into every PostgreSQL block, so a test run used the `dev` database, and
wrote only a `dev` block for SQLite. `load(…; scaffold = true)` passes no name, so only its SQLite file changes: it gains the two blocks.

| for the name `f1` (`f1.sqlite` on SQLite) | `dev` | `test` before → now | `prod` before → now |
|---|---|---|---|
| PostgreSQL, MySQL | `f1` | `f1` → `f1_test` | `f1` → `f1`, or the name given (`prod_database`) |
| SQLite | `f1.sqlite` | no block → `f1_test.sqlite` | no block → `f1_prod.sqlite` |

`setup` also:

- asks for the production database name on PostgreSQL and MySQL, after every question it already asked;
- writes a name in quotes when YAML would read it as something else (`:memory:`, a name with a space or a `#`). Such a file did not load,
  or loaded another name;
- adds `.sqlite` to a SQLite file name typed without an extension;
- raises `InvalidConfigurationError` before its first question when the folder already has a `connection.yml`. It used to replace the
  file. `create_db_folder_and_yml` called directly still replaces it.

### How to find the calls to migrate

```
grep -rnE "create_db_folder_and_yml|PormG\.setup\(|scaffold *= *true" --include=*.jl .
```

### Migrate your app

```julia
# before: a second run replaced the file
PormG.setup("db")
# after: remove the file first, or edit it
rm(joinpath("db", "connection.yml")); PormG.setup("db")
```

On PostgreSQL and MySQL, create the `test` database (`f1_test`) before the first test run on a new file. An existing file whose `test` block names the `dev`
database is worth the same change by hand.
