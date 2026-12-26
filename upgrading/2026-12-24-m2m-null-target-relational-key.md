## Many-to-many `add` and `set` refuse a target with no key, and follow a key that is a relation

- **Version**: Unreleased
- **PormG ref**: `src/querybuilder/many_to_many.jl` (`_m2m_target_ids`, `_m2m_key_field`)
- **Recorded**: 2026-12-24
- **Severity**: behavior change (bug fix). A call that wrote a NULL link, or failed on the server, raises before any SQL.

### What changed

`driver.sponsors.set(nothing)` read as "link to nothing", so on SQLite, where the link column allows NULL, it removed the driver's links,
inserted one whose sponsor is NULL and returned `(added = 1, …)`. Where the column refuses NULL, as on PostgreSQL and MySQL, it raised
`IntegrityError` and the links stayed. `add` and `set` now refuse
`nothing`, `missing`, and a row, dictionary or named tuple whose key is one of them.

A target whose primary key is a `OneToOneField` to a text key was formatted by the relational field's own type, which is always
`BIGINT`. The key it ends in decides now, for the owner and the targets of `add`, `remove`, `set` and `clear`. This is for tables PormG did
not create, whose key and link columns are text: PormG itself creates a relational key's column as `BIGINT`. A filter on such a key
is unchanged: it still reads the value as a number, and so does `all()` from an owner with such a key.

| call | before | now |
|---|---|---|
| `driver.sponsors.add(nothing)` | SQLite: a NULL link where the column allows it, else `IntegrityError`; PostgreSQL, MySQL: `IntegrityError` | `InvalidValueError` |
| `driver.sponsors.set(nothing)`, `set([1, missing])` | SQLite, where the column allows NULL: the other links removed and a NULL link written; else `IntegrityError`, the links kept | `InvalidValueError`, the links kept |
| `driver.sponsors.set()`, `set([])` | removes every link | unchanged |
| `driver.sponsors.remove(nothing)` | removes nothing | unchanged |
| `season.cars.add("lotus")`, `Car.code` a `OneToOneField` to a text key | `InvalidValueError` ("not a valid number") | links it |
| `season.cars.add("007")`, the same key | linked `7` | links `"007"` |

### How to find the calls to migrate

```
grep -rnE "\.(add|set)\(" --include=*.jl .
```

Look for a target that can be `nothing`, such as an optional form field.

### Migrate your app

```julia
# before: with no sponsor chosen, a NULL link (SQLite) or an IntegrityError
driver.sponsors.set(sponsor_id)
# after: say what no sponsor means; here, no links
sponsor_id === nothing ? driver.sponsors.clear() : driver.sponsors.set(sponsor_id)
```

A SQLite database may hold NULL links from the old behavior. `driver.sponsors.clear()` removes them with the driver's other links.
