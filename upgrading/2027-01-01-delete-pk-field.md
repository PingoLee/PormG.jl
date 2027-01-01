## `delete()` follows a foreign key to the column its `pk_field` names

- **Version**: Unreleased
- **PormG ref**: `src/querybuilder/deletion.jl` (`_parent_scope`)
- **Recorded**: 2027-01-01
- **Severity**: bug fix that changes rows, and **it deleted the wrong ones**. Only a `ForeignKey` or `OneToOneField` whose `pk_field` is not the primary key of the model it points at. **No action expected** for any other model. If you have such a key, read the last section.

### What changed

`delete()` looked for dependent rows by the primary key of the deleted row, also when the key that points at it holds another column:

```julia
Driver = Models.Model("driver", id = Models.IDField(), number = Models.IntegerField(unique = true), surname = Models.CharField())
Result = Models.Model("result", id = Models.IDField(),
  driver = Models.ForeignKey(Driver, pk_field = "number", on_delete = "CASCADE"))

# Prost has id 1 and number 27. Mansell has id 27 and number 1.
M.Driver.objects.filter("surname" => "Prost").delete()
```

| `on_delete` | before | now |
|---|---|---|
| `CASCADE` | deleted Mansell's results | deletes Prost's |
| `SET_NULL`, `SET_DEFAULT` | wrote Mansell's rows | writes Prost's |
| `PROTECT`, `RESTRICT` | refused or allowed by Mansell's rows | by Prost's |

For `CASCADE` and `SET_NULL` nothing was raised when the database had PormG's own constraints, or none. With `ON DELETE CASCADE` in the
database, Prost's rows went as well, without being in the returned count. A `PROTECT` key that looked at the wrong driver could end in the
database's own `IntegrityError`.

A `CASCADE` key from a table to another column of **itself** is now refused with `QueryBuildError` when the row has children. Clear the
key first (`update("parent" => nothing)`), or delete the children first.

### How to find the calls to migrate

List the keys that name a column, and check whether it is the primary key of the model they point at:

```
grep -rnE 'pk_field *= *[":]' --include=*.jl .
```

### Migrate your app

No code changes. If you have such a key and have deleted parents through it, look for dependents that are gone or whose key is `NULL`
although their parent is still there, and for rows that point at a parent that is not.
