## A `__@yyyy_mm` filter value with a trailing newline raises `InvalidValueError` under every operator (#1948)

- **Version**: Unreleased
- **PormG ref**: #1948 ; `src/Models.jl` (`format_yyyy_mm`)
- **Recorded**: 2026-12-16
- **Severity**: behavior change, a bug fix. A value that matched no row under `@in` (and under `=` on a
  `DateTimeField`), the wrong boundary month under `@lt`/`@gte` on a `DateTimeField`, and the right month under a
  `DateField`'s comparison operators, is refused. No other value changes, and no SQL changes.

### What changed

`format_yyyy_mm` checked a bucket's shape with a pattern that ended at `$`, which also matches before a final
newline, so `"1991-03\n"` passed. What happened next depended on the operator:
- On a `DateField`, the comparison operators read the year and the month from the text and built the March range.
- `@in`, and every operator on a `DateTimeField`, bound the text itself, newline included, against
  `to_char(…, 'YYYY-MM')`. So `@in` and `=` matched no row. `@lt` and `@gte` compared it as text, where `"1991-03"`
  sorts before `"1991-03\n"`, so `@lt` included March and `@gte` left it out.

The pattern now ends at `\z`, so the value is refused as malformed under every operator, on every engine:

| call | before | now |
|---|---|---|
| `M.Race.objects.filter("date__@yyyy_mm" => "1991-03\n")` | the races of March 1991 | `InvalidValueError`: "… The value is invalid, it must be in the format YYYY-MM" |
| `M.Race.objects.filter("date__@yyyy_mm__@in" => ["1991-03\n"])` | no rows: `to_char(…, 'YYYY-MM') = ANY($1)` with `"1991-03\n"` bound | the same `InvalidValueError` |
| a `DateTimeField` bucket, `filter("updated__@yyyy_mm__@lt" => "1991-03\n")` | rows up to the end of March: `to_char(…) < $1` with `"1991-03\n"` bound | the same `InvalidValueError` |

### How to find the calls to migrate

A month bucket read from a file or a form can end with a newline. Search for the operator and strip the value before
it reaches the filter:

```
grep -rn "@yyyy_mm" --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: a line read from a file kept its newline, and `@in` silently matched nothing
months = readlines(io; keep = true)
M.Race.objects.filter("date__@yyyy_mm__@in" => months).list()

# ✓ after: strip the text first (or read the lines without `keep = true`)
M.Race.objects.filter("date__@yyyy_mm__@in" => strip.(months)).list()
```
