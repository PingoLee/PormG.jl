## `row.<many-to-many>` finds the row's own key when a field has the name of another field's column (#2045)

- **Version**: Unreleased
- **PormG ref**: #2045 ; `src/querybuilder/many_to_many.jl` (`_m2m_row_owner`)
- **Recorded**: 2026-12-29
- **Severity**: bug fix that changes rows, **in `add`, `set`, `remove` and `clear` too**. Only a many-to-many on a model where one field has the name of the key's field as its `db_column`. **No action expected** for any other model.

### What changed

A row read with no `values(...)` holds its columns by their names in the database. On this model the column `id` is the driver's
number, and the accessor took it for the driver's key:

```julia
Driver = Models.Model("driver",
  id = Models.IDField(db_column = "code"),
  number = Models.IntegerField(db_column = "id"),
  teams = Models.ManyToManyField("Team", through = "Seat"))

driver = M.Driver.objects.filter("id" => 1).first()   # code 1, number 7
driver.teams.add(3)                                   # before: linked team 3 to the driver with code 7    now: to code 1
```

| the row was read with | before | now |
|---|---|---|
| no `values(...)` | the links of another row were read and written | the row's own |
| `values("id")` | the row's own | `QueryBuildError`: the row does not say which of the two fields its `id` is |

### How to find the calls to migrate

List the columns with a name of their own, and look for one that is also the name of the model's primary key field:

```
grep -rnE 'db_column *= *"' --include=*.jl .
```

### Migrate your app

```julia
# before
driver = M.Driver.objects.filter("id" => 1).values("id").first()
driver.teams.all().list()
# after: the whole row
driver = M.Driver.objects.filter("id" => 1).first()
driver.teams.all().list()
```

On such a model, check the links that were written through the accessor.
