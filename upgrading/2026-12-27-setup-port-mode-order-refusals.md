## `connection.yml` is created with mode 600, and a bad port, adapter or `SQLOrder` keyword is refused by PormG

- **Version**: Unreleased
- **PormG ref**: `src/Generator.jl` (`create_db_folder_and_yml`), `src/tools.jl` (`setup`), `src/querybuilder/types.jl` (`SQLOrder`)
- **Recorded**: 2026-12-27
- **Severity**: behavior change. The first row can stop an application that runs as another user from reading a new file.

### What changed

| | before | now |
|---|---|---|
| `setup`, `create_db_folder_and_yml` or `load(path; scaffold = true)` creates `connection.yml` (Linux, macOS) | readable by every user of the machine, as the umask allows | mode `600`, its owner only; a file already there keeps its mode |
| `create_db_folder_and_yml(port = "abc")`, or `port = 0` with PostgreSQL or MySQL | written; `load` or the connection failed later | `InvalidConfigurationError`, nothing written |
| `create_db_folder_and_yml(port = "05433")` | written as `05433`, which YAML reads as 2843 | written as `5433` |
| `create_db_folder_and_yml(adapter = "oracle")` | written; `load` refused it | `InvalidConfigurationError`, nothing written |
| `create_db_folder_and_yml(adapter = "mysql")` | written as `mysql`, which `load` refused | written as `MySQL` |
| `setup`, a port that is not one | written | asked again |
| `setup`, the password on a terminal (Linux, macOS) | shown while typed | not shown |
| `SQLOrder("number"; nulls = "last")`, `SQLOrder("number"; orientation = :desc)` | `TypeError` | `QueryBuildError` |
| `order_by(SQLOrder(SQLField(F("points"))))`, no label | `MethodError` | `QueryBuildError` |

### How to find the calls to migrate

```
grep -rnE "create_db_folder_and_yml|PormG\.setup|scaffold *= *true|SQLOrder\(|SQLField\(" --include=*.jl .
```

### Migrate your app

```julia
# before: a deploy script writes the file as one user, and the server reads it as another
PormG.Generator.create_db_folder_and_yml(path = "db", database = "f1", password = ENV["F1_DB_PASSWORD"])
# after: give the server's group access, once the file has the group it needs
PormG.Generator.create_db_folder_and_yml(path = "db", database = "f1", password = ENV["F1_DB_PASSWORD"])
chmod(joinpath("db", "connection.yml"), 0o640)
```

A script that feeds prepared answers to `setup` through a pipe needs no change, unless it answered the port question with something
that is not a port: that answer is now asked again, and the next line is read in its place.
