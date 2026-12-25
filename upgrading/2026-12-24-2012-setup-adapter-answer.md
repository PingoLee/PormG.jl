## `setup` accepts the adapter's name, offers MySQL, and asks again for an answer it does not know (#2012, #2026)

- **Version**: Unreleased
- **PormG ref**: #2012, #2026, `src/tools.jl` (`setup`, `_ask_adapter`, `_ask_postgres_driver`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change, `PormG.setup` only. A script that feeds it prepared answers can be asked one more question,
  and one that answered `3` or `mysql` writes a MySQL file.

### What changed

The first question of the wizard took every answer except `2` as PostgreSQL, without a message.

| answer to the first question | before | now |
|---|---|---|
| empty, `1`, `2` | PostgreSQL, PostgreSQL, SQLite | unchanged |
| `postgresql` or `postgres`, any case | PostgreSQL | unchanged |
| `sqlite`, any case | PostgreSQL | SQLite |
| `3`, or `mysql` in any case | PostgreSQL | MySQL |
| anything else | PostgreSQL | the accepted answers, then the question again |

At the end of the input the question takes its default, PostgreSQL, so a script never loops.

MySQL is asked for the database name, host, user, password and port (default 3306), and not for a PostgreSQL driver, so its later
answers come one question earlier than PostgreSQL's.

The driver question, asked for PostgreSQL only, takes a number too: `1` or `LibPQ`, `2` or `Postgres` (or `Postgres.jl`). `1`, `2` and
`Postgres.jl` were refused and asked again. An empty answer still writes no `postgres_driver:` key.

The text of both questions changed. A script that waits for a prompt before it answers has to wait for the new one:

| before | now |
|---|---|
| `Choose database adapter (1: PostgreSQL, 2: SQLite) [Default 1]:` | `Choose database (1: PostgreSQL, 2: SQLite, 3: MySQL) [Default 1]:` |
| `PostgreSQL driver (LibPQ or Postgres) [Default: LibPQ]:` | `PostgreSQL driver (1: LibPQ, 2: Postgres.jl) [Default 1]:` |

### How to find the calls to migrate

```
grep -rnE "PormG\.setup\(|[^_a-z]setup\(" --include=*.jl --include=*.sh .
```

### Migrate your app

A script whose first answer is none of the accepted ones reads its next answers one question late. Give the number or the name:

```julia
# before: PostgreSQL, whatever the word
answers = "pg\nf1\n"
# after
answers = "postgresql\nf1\n"
```

A script that answered `3` or `mysql` got PostgreSQL. To keep it, answer `1`. To get MySQL, also remove the driver's answer (the line
after the port): left in, it is read as the time zone, and every later answer moves one question.
