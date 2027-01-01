## A row read without `values()` is keyed by the field's name, not by its column's

- **Version**: Unreleased
- **PormG ref**: #2080 ; `src/querybuilder/object_manager.jl` (`_wildcard_sql`)
- **Recorded**: 2027-01-02
- **Severity**: breaking for a read with no `values()`, or with `values("*")`, on a model that has a field whose `db_column` differs from the field's name. It also stops two silent wrong writes. A model with no such field renders the same SQL and returns the same rows.

### What changed

Such a read sent `SELECT *`, so the row had the database's column names. It now names the columns, and every row has the field's:

```julia
Driver = Models.Model("driver", id = Models.IDField(db_column = "driver_pk"), born = Models.DateField(db_column = "dob"), surname = Models.CharField())

row = M.Driver.objects.get("surname" => "Senna")
# before
row.driver_pk ; row.dob          # row.id and row.born were not there
# now
row.id ; row.born                # row.driver_pk and row.dob are not there
```

`list()`, `first()`, `last()`, `get()`, `list(:dict)`, `list(:json)`, `DataFrame(query)`, the rows of a many-to-many or reverse
accessor, `prefetch_related()` and the existing row of `get_or_create()` all follow. `values("born")` and `list(T)` did already.

**The wrong writes.** When one field's column had the name of another field (`id` stored in `driver_pk`, and `old_id` stored in `id`),
`row.id` was `old_id`'s value. `row.save()` and `row.delete()` then wrote the driver with **that** key, with no error. A
many-to-many `add(row)` linked that one. They now write the row that was read. If a model of yours has such a pair, check the rows your
code saved or deleted this way.

Five more differences, for these models only:

- **A column the model does not declare leaves the row.** `SELECT *` returned every column of the table. Declare the field to read it.
- The columns come in the order the model declares its fields, where they came in the table's order. `DataFrame(query)` shows it.
- `values("*", "id")` and `values("*", "note" => x)` are refused when `id` and `note` are fields of the model, as on any other model:
  the wildcard has them now. If you added `"id"` beside `"*"` to get the key, remove it. `values("*", "obs" => x)`, where
  `obs` is only a column's name, is now accepted.
- **`values("*", "n" => Count(…))` groups by the model's key**, and by every field in a model with no key. It grouped by the table's first
  column, so a table whose first column is not its key added several rows into one, and its counts change now. The opposite can happen
  in a model that does not declare its table's key: two rows that differ only in that column become one. PostgreSQL refuses the
  query when the model's key is not the table's `PRIMARY KEY`; name the fields in `values(...)` there.
- A reverse accessor and `prefetch_related()` answer on a row whose names cross, which raised `QueryBuildError`.

### How to find the calls to migrate

List the renamed fields. With none, there is nothing to do:

```
grep -rnE 'db_column *= *"' --include=*.jl .
```

For each column name it prints, search where a row is read by it, as `row.dob`, `row[:dob]`, `df.dob` or `"dob"` in the code that reads
your JSON:

```
grep -rnE '(\.|:|")dob\b' .
```

For a table with columns that the model leaves out, let `inspectdb` write the model from the database, and compare its fields with yours.

### Migrate your app

```julia
# before
df = DataFrame(M.Driver.objects.filter("active" => true)); df.dob
# after
df = DataFrame(M.Driver.objects.filter("active" => true)); df.born
```

Code that worked around it with `values("id", "born", …)` runs as before. Code that did it with `values("*", "id", …)` raises
`QueryBuildError`: write `values("*")`, or nothing. This finds the calls:

```
grep -rnE 'values\("\*", *"' --include=*.jl .
```
