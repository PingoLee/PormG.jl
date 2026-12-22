## Many-to-many `set` keeps a link whose integer key is given as text

- **Version**: Unreleased
- **PormG ref**: `src/querybuilder/many_to_many.jl` (`set`)
- **Recorded**: 2026-12-22
- **Severity**: behavior change (bug fix). `set` no longer rewrites a link whose key is given as integer text.

### What changed

`add` has taken an integer key as a number or as its text (`5`, `"5"`) for one target. `set` compared the text with the
integers it read from the through table, found no match, and so deleted every link given as text and inserted it again.
The set of linked rows came out right, but each link row got a new id, and the returned counts included links that had
not changed.

| call, with sponsors 1 and 2 already linked | before | now |
|---|---|---|
| `driver.sponsors.set("1", "2")` | `(added = 2, removed = 2)`, two rows deleted and inserted again | `(added = 0, removed = 0)`, nothing written |
| `driver.sponsors.set("2", "3")` | `(added = 2, removed = 2)` | `(added = 1, removed = 1)` |
| `driver.sponsors.set(1, 2)` | `(added = 0, removed = 0)` | unchanged |

### How to find the calls to migrate

Only code that reads what `set` returns is affected, when its ids are text, such as ids taken from a form:

```
grep -rnE "\.set\(" --include=*.jl .
```

### Migrate your app

Nothing in the call changes. The counts are smaller now, and zero when nothing changed; a check such as
`result.added == length(ids)` must compare the links instead.
