## `setup` accepts the adapter's name, and asks again for an answer it does not know (#2012)

- **Version**: Unreleased
- **PormG ref**: #2012, `src/tools.jl` (`setup`, `_ask_adapter`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change, `PormG.setup` only. A script that feeds it prepared answers can be asked one more question.

### What changed

The first question of the wizard took every answer except `2` as PostgreSQL, without a message.

| answer to "Choose database adapter" | before | now |
|---|---|---|
| empty, `1`, `2` | PostgreSQL, PostgreSQL, SQLite | unchanged |
| `postgresql` or `postgres`, any case | PostgreSQL | unchanged |
| `sqlite`, any case | PostgreSQL | SQLite |
| `mysql`, any case | PostgreSQL | a pointer to the documentation's `connection.yml` for MySQL, then the question again |
| anything else | PostgreSQL | the accepted answers, then the question again |

At the end of the input the question takes its default, PostgreSQL, so a script never loops.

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
