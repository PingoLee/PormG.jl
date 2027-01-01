## A key takes the type of the field it references

- **Version**: Unreleased
- **PormG ref**: #2081 ; `src/Models.jl` (`value_field`, `_collect_key_chain_contradiction!`), `src/Dialect.jl` (`_get_column_type`)
- **Recorded**: 2027-01-02
- **Severity**: changes data and schema for a `ForeignKey` or `OneToOneField` that references a **text, date, UUID or other non-integer** column. `makemigrations` proposes a change for its table on SQLite. **No action expected** for a key to an integer column, whatever its width: same SQL, same column, no migration. Three wrong declarations now raise in any model.

### What changed

A key was a `BIGINT` that took numbers, whatever it pointed at:

```julia
Driver = Models.Model("driver", id = Models.IDField(), code = Models.CharField(max_length = 3, unique = true))
Result = Models.Model("result", id = Models.IDField(), driver = Models.ForeignKey(Driver, pk_field = "code", on_delete = "CASCADE"))
```

| | before | now |
|---|---|---|
| the column on PostgreSQL and MySQL | `BIGINT`, and the server refused the constraint | `VARCHAR(3)` |
| the column on SQLite | `INTEGER`: `"007"` was stored as `7` | `TEXT(3)` |
| `create("driver" => "SEN")`, `filter("driver" => "SEN")` | `InvalidValueError` | runs |
| `filter("driver" => "007")` on SQLite | the results of `"7"` too | only those of `"007"` |
| deleting driver `"7"` on SQLite | deleted the results of `"007"` | deletes its own |
| `default = "SEN"` | refused | accepted |
| `row.driver` | a number | what the referenced field gives: a `String`, a `Date`, … |

The reverse accessor, `prefetch_related()`, the many-to-many calls and the link table PormG creates follow the same type.

`set_models` and `makemigrations` now raise `ModelDefinitionError` for:

- a `pk_field` that names no field or column of its target (it was accepted, and the join failed later);
- keys that lead back to themselves, which have no type;
- a key's `default` that the referenced field cannot hold. An integer key's `default = "SEN"` was refused by `ForeignKey(...)` itself,
  with `FieldValidationError`; it is now `set_models` that refuses it.

### How to find the calls to migrate

List the keys that name a column, and the models whose primary key is not an integer:

```
grep -rnE '(ForeignKey|OneToOneField)\(.*pk_field' --include=*.jl .
grep -rnE '(CharField|DateField|UUIDField|DateTimeField|DecimalField)\(.*primary_key *= *true' --include=*.jl .
```

Keep the keys that end in a column that is not an integer. With none, there is nothing to do.

### Migrate your app

1. Run `makemigrations`. For such a key on **SQLite** it proposes `INTEGER` to `TEXT`. The table is rebuilt and every row is kept.
2. **Zeros that SQLite dropped do not come back.** `7` was stored for both `"007"` and `"7"`, and after the change it is `"7"`. A row whose
   value no parent holds is counted (with `db_constraint = false`, one that joined and would stop joining), and `migrate` refuses the plan. Correct those rows first. A `"007"` that now reads `"7"`, where
   a parent `"7"` exists, **cannot be detected**: compare those rows with your source. This lists the values at risk:

   ```julia
   M.Driver.objects.filter("code__@startswith" => "0").list()
   ```

3. On **PostgreSQL** and **MySQL**, a table created by hand already has the right column, and `makemigrations` no longer proposes to
   change it to `BIGINT`. A `BIGINT` column for a key to a date or a UUID column is refused by the plan: change it by hand.
4. Code that read the key as a number reads text now: `row.driver == 7` becomes `row.driver == "7"`.
