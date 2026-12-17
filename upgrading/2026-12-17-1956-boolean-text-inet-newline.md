## A boolean's text has one reading on `default=`, the catalog and array elements; an IP address with a newline inside is refused (#1956)

- **Version**: Unreleased
- **PormG ref**: #1956 ; `src/Models.jl` (`_bool_of_text`), `src/models/fields.jl` (`BooleanField`, `normalize_bool_default`), `src/migrations/introspection.jl` (`_coerce_default`), `src/models/pg_array.jl` (`pg_array_element_value(::CBool, …)`), `src/models/network_address.jl` (`_IP_DECIMAL`, `_IPV6_GROUP`)
- **Recorded**: 2026-12-17
- **Severity**: behavior change. `BooleanField(default = "01")`, `" true"` and a few other texts that loaded are refused,
  `"t"`/`"TRUE"` load where they were refused, and an IP address or network whose text has a newline inside it is
  refused where it was stored without the newline.

### What changed

**Booleans.** A `BooleanField` default read text with Julia's `parse(Bool, string(x))`, the catalog reader with
`parse(Bool, lowercase(strip(…)))` and an array element with its own set, so a text could be a boolean on one path and
not on another. One parser now serves all three, with Django's set (`BooleanField.to_python`): `"true"` and `"t"` in
any case and exactly `"1"` are `true`; `"false"` and `"f"` in any case and exactly `"0"` are `false`; anything else is
refused. A write and a filter of a `BooleanField` still take no text: a `Bool` or the integer `0`/`1`.

| text | `default=` before | catalog before | array-literal element before | now, on all three |
|---|---|---|---|---|
| `"true"` / `"false"` | accepted | accepted | accepted | accepted |
| `"TRUE"`, `"True"` | refused | accepted | accepted | accepted |
| `"t"` / `"f"` | refused | refused | accepted | accepted |
| `"1"` / `"0"` | accepted | accepted | refused | accepted |
| `"01"`, `"00"` | accepted (`true`, `false`) | accepted | refused | refused |
| `" true"`, `"true "` | accepted | accepted | accepted | refused |
| `"yes"`, `"no"` | refused | refused | refused | refused |

A refused default raises `FieldValidationError`; a refused element `InvalidValueError`, as before. An element is one of
an array literal (`"{t,f}"`, `"{\"true\"}"`): an unquoted element is trimmed by the literal's parser as before, so
`"{t, f}"` still reads, while a quoted padded one (`"{\" true\"}"`) is refused now. An `ArrayField(BooleanField())`
written or filtered with a literal takes the same elements, so `"{1,0}"` is accepted there now. A Julia vector of text
(`["true"]`) was and is refused: its elements go through the scalar formatter, which takes no text.

A catalog default the reader refuses is warned about and dropped (#1932). PostgreSQL's catalog prints `true`/`false`
and MySQL's cleaner folds `"0"`/`"1"`, so their defaults read as before. SQLite's cleaner folds exactly
`1`/`true`/`t`/`0`/`false`/`f`; a default written by hand in another spelling (`DEFAULT '01'`, `DEFAULT ' true'`), which
was read as `true`, is now warned about and dropped, and the declared default plans its `SET DEFAULT`.

**IP addresses.** `GenericIPAddressField` and `CIDRField` matched each piece of an address with a pattern ending at `$`,
which also matches before a final newline, and the number parser then skipped it. So a newline inside the address
vanished:

| value | before | now |
|---|---|---|
| `"10.0.0\n.1"` | stored `10.0.0.1` | `InvalidValueError` (a default: `FieldValidationError`) |
| `"fe80\n::1"` | stored `fe80::1` | the same refusal |
| `"10.0.0.1\n"`, `" 10.0.0.1 "` | stored `10.0.0.1` | stored `10.0.0.1` (the whole value is still trimmed) |

### How to find the calls to migrate

```
grep -rn "BooleanField(.*default *= *\"" --include=*.jl .
```

### Migrate your app

```julia
# ✗ before: text that loaded by accident
finished = Models.BooleanField(default = "01")

# ✓ after: a Bool (or "1"/"true"/"t")
finished = Models.BooleanField(default = true)
```
