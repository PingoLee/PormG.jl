# Random queries with two readers: `build` writes one as PormG calls, `answer` works its rows out in Julia. Read by the
# sample (`test_query_oracle.jl`: a fixed seed on SQLite) and by the long run (`long_run.jl`: any seed and engine).
#
# `answer` never reads what PormG renders. It joins the rows below by nested loops and evaluates the conditions with SQL's
# three-valued logic, by the rules the documentation states:
#   - the join types, `docs/src/read/values_and_joins.md` → *Join Types*, and two paths that read one join, `custom_joins.md`;
#   - NULL in a condition, `filters_and_aggregates.md` → *NULL semantics*, *nothing and missing as a filter value*, and a
#     subquery under `@nin`, which leaves its NULLs out;
#   - where NULLs sort, *Ordering and NULL Placement*; what a terminal does on a slice, `read/index.md`;
#   - what a delete does to the rows that point at it, `write/delete.md`.
# Where the documentation does not say, the answer is Django's, and the line says so.
#
# A query PormG refuses has no answer to compare: the runner counts it by its message.
module QueryOracle
# Interpreted: a query is a tree of tuples, and compiling each function for each tree took most of the run.
Base.Experimental.@compiler_options compile=min optimize=0 infer=false

using PormG
using Dates
using Random
using PormG.QueryBuilder: F, Q, Qor, Exists, NotExists, OuterRef, Subquery, CTE, SQLOrder, Case, When, Value
using PormG.Functions: Count, Sum, Avg, Max, Min, Coalesce, RowNumber, Rank, DenseRank, Lag, Lead, FirstValue, WindowOver
import PormG.Models

# ── the schema ────────────────────────────────────────────────────────────────────────────────────
# Nullable keys and values, a one-to-one, a table related to itself by a key and by a many-to-many, a many-to-many over a link
# model with nullable keys (`tests`) and one over a table PormG names (`sponsors`), and a second level below `Result` (`Note`).
# Two keys name another column than the primary key: `Contract.sponsor` a text, and `Testday.driver` the driver's `number`, which is
# another driver's key. Several columns are not named as their field, and some carry the name of another field of the model, so a query that takes a
# field's name for its column reads the wrong value rather than failing.
function define(mod::Symbol, key::String)
  @eval Main module $mod
  import PormG.Models
  Circuit = Models.Model("pormg_qo_circuit", id = Models.IDField(generated = false), name = Models.CharField(max_length = 40, db_column = "country"),
    country = Models.CharField(max_length = 40, null = true, db_column = "name"))
  Team = Models.Model("pormg_qo_team", id = Models.IDField(generated = false, db_column = "team_pk"), name = Models.CharField(max_length = 40),
    country = Models.CharField(max_length = 40, null = true))
  Sponsor = Models.Model("pormg_qo_sponsor", id = Models.IDField(generated = false), name = Models.CharField(max_length = 40, unique = true),
    budget = Models.IntegerField(null = true))
  Race = Models.Model("pormg_qo_race", id = Models.IDField(generated = false), year = Models.IntegerField(),
    name = Models.CharField(max_length = 40, null = true), day = Models.DateField(null = true),
    circuit = Models.ForeignKey(Circuit, related_name = "races", null = true, on_delete = "SET_NULL", db_column = "circuit_id"))
  Driver = Models.Model("pormg_qo_driver", id = Models.IDField(generated = false), surname = Models.CharField(max_length = 40),
    number = Models.BigIntegerField(unique = true), wins = Models.IntegerField(default = 0), active = Models.BooleanField(null = true), rating = Models.IntegerField(null = true, db_column = "team"),
    team = Models.ForeignKey(Team, related_name = "drivers", null = true, on_delete = "SET_NULL", db_column = "chief"),
    chief = Models.ForeignKey("Driver", related_name = "students", null = true, on_delete = "SET_NULL", db_column = "chief_id"),
    races = Models.ManyToManyField(Race, through = "Result", related_name = "drivers"),
    tests = Models.ManyToManyField(Race, through = "Testday", related_name = "testers"),
    mentors = Models.ManyToManyField("Driver", through = "Mentoring", source_field = "pupil", target_field = "mentor", related_name = "pupils"),
    sponsors = Models.ManyToManyField(Sponsor, related_name = "drivers"))
  Result = Models.Model("pormg_qo_result", id = Models.IDField(generated = false),
    driver = Models.ForeignKey(Driver, related_name = "results", on_delete = "CASCADE"),
    race = Models.ForeignKey(Race, related_name = "results", on_delete = "CASCADE"),
    team = Models.ForeignKey(Team, related_name = "results", null = true, on_delete = "SET_NULL"),
    position = Models.IntegerField(null = true, db_column = "points"), points = Models.IntegerField(null = true, db_column = "position"))
  Note = Models.Model("pormg_qo_note", id = Models.IDField(generated = false),
    result = Models.ForeignKey(Result, related_name = "notes", on_delete = "CASCADE"), level = Models.IntegerField(null = true))
  Testday = Models.Model("pormg_qo_testday", id = Models.IDField(generated = false),
    driver = Models.ForeignKey(Driver, pk_field = "number", related_name = "testdays", null = true, on_delete = "CASCADE"),
    race = Models.ForeignKey(Race, related_name = "testdays", null = true, on_delete = "SET_NULL"), laps = Models.IntegerField(null = true))
  Mentoring = Models.Model("pormg_qo_mentoring", id = Models.IDField(generated = false),
    pupil = Models.ForeignKey(Driver, related_name = "lessons", on_delete = "CASCADE", db_column = "mentor"),
    mentor = Models.ForeignKey(Driver, related_name = "teachings", on_delete = "CASCADE", db_column = "pupil"), season = Models.IntegerField(null = true))
  Contract = Models.Model("pormg_qo_contract", id = Models.IDField(generated = false), worth = Models.IntegerField(null = true),
    driver = Models.ForeignKey(Driver, related_name = "contracts", on_delete = "CASCADE"),
    sponsor = Models.ForeignKey(Sponsor, pk_field = "name", related_name = "contracts", null = true, on_delete = "CASCADE"))
  License = Models.Model("pormg_qo_license", id = Models.IDField(generated = false),
    driver = Models.OneToOneField(Driver, related_name = "license", on_delete = "CASCADE"), points = Models.IntegerField(null = true))
  Models.@models Circuit Team Sponsor Race Driver Result Note Testday Mentoring Contract License
  end
  m = Base.invokelatest(getglobal, Main, mod)
  Base.invokelatest(PormG.Models.set_models, m; key)
  return m
end

const N = nothing
# A parent before its children. `:link` is the table of `Driver.sponsors`.
const ORDER = (:circuit, :team, :sponsor, :race, :driver, :result, :note, :testday, :mentoring, :contract, :license, :link)
# table => its columns, each (name, `:int`, `:text`, `:bool` or `:date`, nullable). Keys last, so a generator can leave them out.
const COLUMNS = Dict(
  :circuit => [(:id, :int, false), (:name, :text, false), (:country, :text, true)],
  :team => [(:id, :int, false), (:name, :text, false), (:country, :text, true)],
  :sponsor => [(:id, :int, false), (:name, :text, false), (:budget, :int, true)],
  :race => [(:id, :int, false), (:year, :int, false), (:name, :text, true), (:day, :date, true), (:circuit, :int, true)],
  :driver => [(:id, :int, false), (:surname, :text, false), (:number, :int, false), (:wins, :int, false), (:active, :bool, true), (:rating, :int, true), (:team, :int, true), (:chief, :int, true)],
  :result => [(:id, :int, false), (:position, :int, true), (:points, :int, true), (:driver, :int, false), (:race, :int, false), (:team, :int, true)],
  :note => [(:id, :int, false), (:level, :int, true), (:result, :int, false)],
  :testday => [(:id, :int, false), (:laps, :int, true), (:driver, :int, true), (:race, :int, true)],
  :mentoring => [(:id, :int, false), (:season, :int, true), (:pupil, :int, false), (:mentor, :int, false)],
  :contract => [(:id, :int, false), (:worth, :int, true), (:driver, :int, false), (:sponsor, :text, true)],
  :license => [(:id, :int, false), (:points, :int, true), (:driver, :int, false)],
  :link => [(:driver, :int, false), (:sponsor, :int, false)])                    # its own key is the database's
# child column => (parent, the column of it the key names, what a delete of the parent does)
const KEYS = Dict(
  (:race, :circuit) => (:circuit, :id, :set_null), (:driver, :team) => (:team, :id, :set_null), (:driver, :chief) => (:driver, :id, :set_null),
  (:result, :driver) => (:driver, :id, :cascade), (:result, :race) => (:race, :id, :cascade), (:result, :team) => (:team, :id, :set_null),
  (:note, :result) => (:result, :id, :cascade), (:testday, :driver) => (:driver, :number, :cascade), (:testday, :race) => (:race, :id, :set_null),
  (:mentoring, :pupil) => (:driver, :id, :cascade), (:mentoring, :mentor) => (:driver, :id, :cascade), (:contract, :driver) => (:driver, :id, :cascade),
  (:contract, :sponsor) => (:sponsor, :name, :cascade), (:license, :driver) => (:driver, :id, :cascade),
  (:link, :driver) => (:driver, :id, :cascade), (:link, :sponsor) => (:sponsor, :id, :cascade))

# One join: the key of the row left, the table reached, the key of the row reached. `nullable` is the key's (LEFT over a nullable
# one); `outward` says a row may have no match whatever the key: a reverse key or a many-to-many. `many` says it may have several.
struct Hop
  from::Symbol
  table::Symbol
  to::Symbol
  nullable::Bool
  outward::Bool
  many::Bool
end
_fk(table, column) = [Hop(column, KEYS[(table, column)][1], KEYS[(table, column)][2], only(c[3] for c in COLUMNS[table] if c[1] === column), false, false)]
_rev(table, column; one = false) = [Hop(KEYS[(table, column)][2], table, column, only(c[3] for c in COLUMNS[table] if c[1] === column), true, !one)]
_m2m(link, near, far) = [Hop(KEYS[(link, near)][2], link, near, false, true, true), Hop(far, KEYS[(link, far)][1], KEYS[(link, far)][2], false, true, false)]
const RELATIONS = Dict{Symbol,Dict{String,Vector{Hop}}}(
  :circuit => Dict("races" => _rev(:race, :circuit)),
  :team => Dict("drivers" => _rev(:driver, :team), "results" => _rev(:result, :team)),
  :sponsor => Dict("drivers" => _m2m(:link, :sponsor, :driver), "contracts" => _rev(:contract, :sponsor)),
  :race => Dict("circuit" => _fk(:race, :circuit), "results" => _rev(:result, :race), "testdays" => _rev(:testday, :race),
    "drivers" => _m2m(:result, :race, :driver), "testers" => _m2m(:testday, :race, :driver)),
  :driver => Dict("team" => _fk(:driver, :team), "chief" => _fk(:driver, :chief), "students" => _rev(:driver, :chief), "results" => _rev(:result, :driver),
    "testdays" => _rev(:testday, :driver), "lessons" => _rev(:mentoring, :pupil), "teachings" => _rev(:mentoring, :mentor),
    "license" => _rev(:license, :driver; one = true), "races" => _m2m(:result, :driver, :race), "tests" => _m2m(:testday, :driver, :race),
    "mentors" => _m2m(:mentoring, :pupil, :mentor), "pupils" => _m2m(:mentoring, :mentor, :pupil), "sponsors" => _m2m(:link, :driver, :sponsor), "contracts" => _rev(:contract, :driver)),
  :result => Dict("driver" => _fk(:result, :driver), "race" => _fk(:result, :race), "team" => _fk(:result, :team), "notes" => _rev(:note, :result)),
  :note => Dict("result" => _fk(:note, :result)),
  :testday => Dict("driver" => _fk(:testday, :driver), "race" => _fk(:testday, :race)),
  :mentoring => Dict("pupil" => _fk(:mentoring, :pupil), "mentor" => _fk(:mentoring, :mentor)),
  :contract => Dict("driver" => _fk(:contract, :driver), "sponsor" => _fk(:contract, :sponsor)),
  :license => Dict("driver" => _fk(:license, :driver)))
# The many-to-many names, whose link rows `add`, `remove` and `set` write.
const LINKS = Dict("sponsors" => (:link, :driver, :sponsor))

# ── the rows ──────────────────────────────────────────────────────────────────────────────────────
const Row = Dict{Symbol,Any}
const Tables = Dict{Symbol,Vector{Row}}
const DAYS = [Date(1988, 12, 31), Date(1989, 1, 1), Date(1989, 7, 2), Date(1990, 7, 2)]
# Two that differ by case only, one that holds another, and one made of LIKE's wildcards.
const WORDS = ("Alba", "Brno", "Como", "Dakar", "Como B", "alba", "C_m%")

# Small tables with NULLs, repeated values, ties and, now and then, an empty one. The keys start at 1 in every table, so a
# query that reads the key of the wrong table still finds rows, and the wrong ones.
function random_tables(rng)
  tables = Tables()
  sizes = Dict(:circuit => 2:3, :team => 2:3, :sponsor => 2:4, :race => 2:5, :driver => 3:6, :result => 3:10, :note => 0:5,
               :testday => 0:6, :mentoring => 0:5, :contract => 0:5, :license => 0:3, :link => 0:6)
  for table in ORDER
    n = rand(rng, sizes[table])
    rows = tables[table] = Row[]
    for id in 1:n
      row = Row(:id => id)
      for (column, type, nullable) in COLUMNS[table]
        column === :id && continue
        row[column] = nullable && rand(rng) < 0.3 ? N :
          haskey(KEYS, (table, column)) ? _some_key(rng, tables, table, column, id) :
          type === :text ? rand(rng, WORDS) : type === :bool ? rand(rng, Bool) : type === :date ? rand(rng, DAYS) :
          column === :year ? rand(rng, 1988:1990) : rand(rng, 0:3)
      end
      table === :sponsor && (row[:name] = WORDS[id])                             # unique, and a key names it
      table === :driver && (row[:number] = n + 1 - id)                           # unique, and the key of another driver
      push!(rows, row)
    end
  end
  unique!(row -> row[:driver], tables[:license])                                 # one-to-one
  unique!(row -> (row[:driver], row[:sponsor]), tables[:link])                   # PormG's own link table holds a pair once
  return tables
end
function _some_key(rng, tables, table, column, id)
  parent = KEYS[(table, column)][1]
  parent === table && return id == 1 ? N : rand(rng, 1:id-1)                     # a tree: no row is its own ancestor
  return rand(rng, tables[parent])[KEYS[(table, column)][2]]
end

# ── conditions ────────────────────────────────────────────────────────────────────────────────────
# A condition is `(:and, parts…)`, `(:or, parts…)`, `(:exists, positive, query, pairs)`, with `pairs` the `inner column =>
# outer path` of its `OuterRef`s, `(:in, path, positive, query)` over a one-column subquery, `(:cmp, path, op, path)` between
# two columns, or a leaf `(path, op, value)`.
const NEGATED = (:ne, :nin, :nrange, :ncontains, :nstartswith, :nendswith)
_and3(xs) = any(x -> x === false, xs) ? false : any(isnothing, xs) ? N : true
_or3(xs) = any(x -> x === true, xs) ? true : any(isnothing, xs) ? N : false
_not3(x) = x === N ? N : !x

function compare(op::Symbol, x, v)
  op === :isnull && return (x === N) == v
  (op === :eq && v === N) && return x === N                                      # `=> nothing` is `@isnull => true`
  if op === :in || op === :nin
    listed = [e for e in v if e !== N]
    null = length(listed) < length(v)                                            # a `nothing` in the list is the NULL test
    found = x === N ? (isempty(listed) ? false : N) : x in listed
    op === :in && return null ? _or3((found, x === N)) : found
    return null ? _and3((x === N && isempty(listed) ? true : _not3(found), x !== N)) : _not3(found)
  end
  x === N && return N
  op === :range && return v[1] <= x <= v[2]
  op === :nrange && return !(v[1] <= x <= v[2])
  op === :eq && return x == v
  op === :ne && return x != v
  op === :gt && return x > v
  op === :gte && return x >= v
  op === :lt && return x < v
  op === :lte && return x <= v
  op === :iexact && return lowercase(x) == lowercase(v)
  op === :icontains && return occursin(lowercase(v), lowercase(x))
  op === :istartswith && return startswith(lowercase(x), lowercase(v))
  op === :iendswith && return endswith(lowercase(x), lowercase(v))
  op === :contains && return occursin(v, x)
  op === :ncontains && return !occursin(v, x)
  op === :startswith && return startswith(x, v)
  op === :nstartswith && return !startswith(x, v)
  op === :endswith && return endswith(x, v)
  op === :nendswith && return !endswith(x, v)
  error("no such operator: $op")
end

# ── the joins ─────────────────────────────────────────────────────────────────────────────────────
mutable struct Join
  parent::Int                # 0 is the base row
  hop::Hop
  inner::Bool                # a path that reaches it asks for INNER
  outer::Bool                # a condition that must see a parent with no row here crosses it
  outward::Bool              # one of its paths is a reverse key or a many-to-many
  promoted::Bool
end
struct Plan
  base::Symbol
  joins::Vector{Join}
  ctes::Vector{Any}          # `(name, rows, aliases, outer path, alias, LEFT?)`
end
Plan(base, joins) = Plan(base, joins, Any[])
# A column of a CTE is written `name.alias` here; its join is the plan's own (`Plan.ctes`), after the relations'.
cte_column(path) = '.' in path
# A path may end in a transform, `day__@year`, which reads the column before it.
const TRANSFORMS = Dict("year" => year, "month" => month, "day" => day, "quarter" => quarterofyear, "week_day" => d -> dayofweek(d) % 7 + 1)
transform(path) = (i = findlast("__@", path); i === N ? (path, N) : (path[1:first(i)-1], path[last(i)+1:end]))
split_path(path) = occursin("__@", path) ? split_path(transform(path)[1]) : cte_column(path) ? ("", Symbol(path)) : (i = findlast("__", path); i === N ? ("", Symbol(path)) : (path[1:first(i)-1], Symbol(path[last(i)+1:end])))
segments(rel) = isempty(rel) ? String[] : String.(split(rel, "__"))

# The joins of a relation path, added to the plan; the number of the last one. Two paths that take the same step share the join.
function reach!(plan::Plan, rel::AbstractString; outer = false)
  at, table, left = 0, plan.base, false
  for s in segments(rel)
    for hop in RELATIONS[table][s]
      left |= hop.nullable
      j = findfirst(x -> x.parent == at && x.hop.from === hop.from && x.hop.table === hop.table && x.hop.to === hop.to, plan.joins)
      if j === N
        push!(plan.joins, Join(at, hop, !left, outer, hop.outward, false))
        j = length(plan.joins)
      else
        plan.joins[j].inner |= !left
        plan.joins[j].outer |= outer
        plan.joins[j].outward |= hop.outward
      end
      at, table = j, hop.table
    end
  end
  return at
end
# A condition needs the parent with no row when it can hold on NULL: a NULL test, or an arm of an OR, which another arm may match.
null_test(op, v) = (op === :isnull && v === true) || (op === :eq && v === N) || (op === :in && N in v)
function reach_condition!(plan, c, in_or = false)
  if c[1] === :and
    foreach(x -> reach_condition!(plan, x, in_or), c[2:end])
  elseif c[1] === :or
    foreach(x -> reach_condition!(plan, x, true), c[2:end])
  elseif c[1] === :exists
    foreach(p -> reach!(plan, split_path(p[2])[1]; outer = in_or), c[4])
  elseif c[1] === :in
    reach!(plan, split_path(c[2])[1]; outer = in_or)
  elseif c[1] === :cmp
    foreach(p -> reach!(plan, split_path(p)[1]; outer = in_or), (c[2], c[4]))
  else
    reach!(plan, split_path(c[1])[1]; outer = in_or || null_test(c[2], c[3]))
  end
end
# Each row of the base table with the rows joined to it, `nothing` where a LEFT join found none.
function joined(plan::Plan, tables::Tables)
  for j in plan.joins   # a parent comes before its children
    j.promoted = (j.outer && j.outward) || (j.parent > 0 && plan.joins[j.parent].promoted)
  end
  rows = [Any[r] for r in tables[plan.base]]
  for j in plan.joins
    next = Vector{Any}[]
    for row in rows
      left = row[j.parent+1]
      key = left === N ? N : left[j.hop.from]
      hits = key === N ? Row[] : [r for r in tables[j.hop.table] if r[j.hop.to] == key]
      isempty(hits) && (j.promoted || !j.inner) && push!(next, [row; N])
      append!(next, [[row; h] for h in hits])
    end
    rows = next
  end
  for (n, (_, body, aliases, path, alias, left)) in enumerate(plan.ctes)   # a CTE's row is the last cell but the later CTEs'
    k = findfirst(==(alias), aliases)
    next = Vector{Any}[]
    for row in rows
      x = cell(plan, row, path)
      hits = x === N ? [] : [b for b in body if b[k] !== N && b[k] == x]
      isempty(hits) && left && push!(next, [row; N])
      append!(next, [Any[row..., h] for h in hits])
    end
    rows = next
  end
  return rows
end
function cell(plan::Plan, row, path)
  path, name = transform(path)
  if name !== N
    x = cell(plan, row, path)
    return x === N ? N : TRANSFORMS[name](x)
  end
  if cte_column(path)
    name, alias = split(path, '.')
    n = findfirst(c -> c[1] == name, plan.ctes)
    found = row[length(plan.joins)+1+n]
    return found === N ? N : found[findfirst(==(alias), plan.ctes[n][3])]
  end
  rel, column = split_path(path)
  at = reach!(plan, rel)
  return row[at+1] === N ? N : row[at+1][column]
end

function holds(plan, tables, row, c)
  c[1] === :and && return _and3([holds(plan, tables, row, x) for x in c[2:end]])
  c[1] === :or && return _or3([holds(plan, tables, row, x) for x in c[2:end]])
  if c[1] === :exists
    outer = [cell(plan, row, p[2]) for p in c[4]]
    return c[2] == !isempty(answer(c[3], tables; also = (inner, r) -> all(i -> compare(:eq, cell(inner, r, c[4][i][1]), something(outer[i], _NoMatch())) === true, eachindex(outer)), reached = first.(c[4])))
  elseif c[1] === :in
    x = cell(plan, row, c[2])
    found = [only(r) for r in answer(c[4], tables)]
    c[3] && return x === N ? (isempty(found) ? false : N) : x in found ? true : N in found ? N : false
    listed = filter(!isnothing, found)                                           # under `@nin` the subquery leaves its NULLs out
    return isempty(listed) ? true : x === N ? N : !(x in listed)
  elseif c[1] === :cmp
    y = cell(plan, row, c[4])
    length(c) > 4 && y !== N && (y += c[5])
    return y === N ? N : compare(c[3], cell(plan, row, c[2]), y)
  end
  return compare(c[2], cell(plan, row, c[1]), c[3])
end
struct _NoMatch end

# ── a query and its answer ────────────────────────────────────────────────────────────────────────
# `values` holds `(alias, expression)`; an expression is a path, `(:count | :sum | :avg | :max | :min, path, distinct)`,
# `(:coalesce, path, literal)`, `(:plus, path, number)`, `(:scalar, query, pairs)` (one value from a correlated subquery) or a window,
# `(:window, function, path, partition paths, order terms)`. `having` holds leaves over aliases. `order` holds
# `(alias, descending, nulls)`, `nulls` one of `:default`, `:first`, `:last`.
Base.@kwdef struct Query
  base::Symbol
  values::Vector{Tuple{String,Any}}
  where::Vector{Any} = Any[]
  having::Vector{Any} = Any[]
  order::Vector{Tuple{String,Bool,Symbol}} = Tuple{String,Bool,Symbol}[]
  distinct::Bool = false
  limit::Union{Nothing,Int} = nothing
  offset::Union{Nothing,Int} = nothing
  ctes::Vector{Any} = Any[]      # each `(name, body, outer path, alias of the body, join type)`; a column of it is `name.alias`
end
changed(q::Query; kw...) = Query(; (f => get(kw, f, getfield(q, f)) for f in fieldnames(Query))...)

is_aggregate(e) = e isa Tuple && e[1] in (:count, :sum, :avg, :max, :min)
is_window(e) = e isa Tuple && e[1] === :window
_paths(e) = e isa AbstractString ? [e] : is_aggregate(e) && length(e) > 3 ? [e[2], e[4][1]] : is_aggregate(e) || e[1] in (:coalesce, :plus) ? [e[2]] : e[1] === :scalar ? [p[2] for p in e[3]] :
            [filter(!isnothing, Any[e[3]]); e[4]; [t[1] for t in e[5]]]

function aggregate(e, xs)
  kind, distinct = e[1], e[3]
  xs = filter(!isnothing, xs)
  distinct && (xs = unique(xs))
  kind === :count && return length(xs)
  isempty(xs) && return N
  return kind === :sum ? sum(xs) : kind === :avg ? sum(xs) / length(xs) : kind === :max ? maximum(xs) : minimum(xs)
end
# The values an aggregate reads in a group. A column of a relation is read once for each way the base row reaches it: another
# to-many join of the query repeats those rows, and a value read twice for that is the inflated answer PormG refuses (#74).
# A fourth element is the condition of a conditional aggregate, which reads NULL where it does not hold.
function aggregated(plan, tables, group, e)
  chain, j = [1], reach!(plan, split_path(e[2])[1])
  while j > 0
    push!(chain, j + 1)
    j = plan.joins[j].parent
  end
  rows = e[1] in (:max, :min) || e[3] ? group : unique(r -> [objectid(r[i]) for i in chain], group)
  return [length(e) < 4 || holds(plan, tables, r, e[4]) === true ? cell(plan, r, e[2]) : N for r in rows]
end
function having_holds(q, r, c)
  c[1] === :and && return _and3([having_holds(q, r, x) for x in c[2:end]])
  c[1] === :or && return _or3([having_holds(q, r, x) for x in c[2:end]])
  return compare(c[2], r[findfirst(x -> x[1] == c[1], q.values)], c[3])
end
# NULL is the largest value: last ascending, first descending, unless the term says otherwise.
function sorts_before(terms, a, b)
  for (i, (_, descending, nulls)) in enumerate(terms)
    x, y = a[i], b[i]
    isequal(x, y) && continue
    (x === N || y === N) && return (x === N) == (nulls === :first || (nulls === :default && descending))
    return descending ? x > y : x < y
  end
  return false
end

"""
The rows of `q` over `tables`, each a tuple in the order of `q.values`, sorted by `q.order` and otherwise in no order that means
anything. `also(plan, row)` narrows them further: the correlation of a subquery.
"""
function answer(q::Query, tables::Tables; also = nothing, reached = String[])
  plan = Plan(q.base, Join[], Any[(name, answer(body, tables), [v[1] for v in body.values], path, alias, type == "LEFT") for (name, body, path, alias, type) in q.ctes])
  for c in q.ctes; reach!(plan, split_path(c[3])[1]); end
  for (_, e) in q.values, p in _paths(e); reach!(plan, split_path(p)[1]); end
  foreach(c -> reach_condition!(plan, c), q.where)
  foreach(p -> reach!(plan, split_path(p)[1]), reached)
  rows = [r for r in joined(plan, tables) if all(c -> holds(plan, tables, r, c) === true, q.where) && (also === nothing || also(plan, r))]
  value(r, e) = e isa AbstractString ? cell(plan, r, e) :
    e[1] === :coalesce ? something(cell(plan, r, e[2]), e[3]) :
    e[1] === :plus ? (x = cell(plan, r, e[2]); x === N ? N : x + e[3]) :
    (found = answer(e[2], tables; also = (inner, s) -> all(p -> compare(:eq, cell(inner, s, p[1]), something(cell(plan, r, p[2]), _NoMatch())) === true, e[3]), reached = first.(e[3]));
     isempty(found) ? N : only(found[1]))
  if any(v -> is_aggregate(v[2]), q.values)
    keys = [e for (_, e) in q.values if !is_aggregate(e)]
    groups = Dict{Any,Vector{Any}}()
    for r in rows; push!(get!(groups, [value(r, e) for e in keys], Any[]), r); end
    isempty(keys) && isempty(groups) && (groups[Any[]] = Any[])                  # no GROUP BY: one row, over no rows too
    out = [Tuple(is_aggregate(e) ? aggregate(e, aggregated(plan, tables, g, e)) : k[findfirst(isequal(e), keys)] for (_, e) in q.values) for (k, g) in groups]
    out = [r for r in out if all(c -> having_holds(q, r, c) === true, q.having)]
  else
    windows = Dict(i => window(plan, rows, e) for (i, (_, e)) in enumerate(q.values) if is_window(e))
    out = [Tuple(is_window(e) ? windows[i][n] : value(r, e) for (i, (_, e)) in enumerate(q.values)) for (n, r) in enumerate(rows)]
  end
  q.distinct && unique!(out)
  if !isempty(q.order)
    at = [findfirst(x -> x[1] == t[1], q.values) for t in q.order]
    sort!(out; lt = (a, b) -> sorts_before(q.order, [a[i] for i in at], [b[i] for i in at]), alg = MergeSort)
  end
  first_row = something(q.offset, 0) + 1
  return out[first_row:min(end, q.limit === N ? length(out) : first_row + q.limit - 1)]
end

# One window function's value for each of `rows`.
function window(plan, rows, (_, kind, path, partition, terms))
  out = Vector{Any}(undef, length(rows))
  parts = Dict{Any,Vector{Int}}()
  for (i, r) in enumerate(rows); push!(get!(parts, [cell(plan, r, p) for p in partition], Int[]), i); end
  key(i) = [cell(plan, rows[i], t[1]) for t in terms]
  for ids in values(parts)
    sort!(ids; lt = (a, b) -> sorts_before(terms, key(a), key(b)), alg = MergeSort)
    for (n, i) in enumerate(ids)
      peers_before = count(j -> sorts_before(terms, key(j), key(i)), ids)
      out[i] = kind === :row_number ? n : kind === :rank ? peers_before + 1 :
        kind === :dense_rank ? length(unique!([key(j) for j in ids if sorts_before(terms, key(j), key(i))])) + 1 :
        kind === :lag ? (n > 1 ? cell(plan, rows[ids[n-1]], path) : N) :
        kind === :lead ? (n < length(ids) ? cell(plan, rows[ids[n+1]], path) : N) :
        cell(plan, rows[ids[1]], path)                                           # first_value
    end
  end
  return out
end

# ── the same query as PormG calls ─────────────────────────────────────────────────────────────────
model(m, table::Symbol) = getproperty(m, Symbol(uppercasefirst(String(table))))
_path(p) = replace(p, '.' => "__")       # a CTE's column is `name__alias` in PormG
_key(path, op) = op === :eq ? _path(path) : string(_path(path), "__@", op)
function condition(m, c)
  c[1] === :and && return Q([condition(m, x) for x in c[2:end]]...)
  c[1] === :or && return Qor([condition(m, x) for x in c[2:end]]...)
  c[1] === :exists && return (c[2] ? Exists : NotExists)(correlated(m, c[3], c[4]))
  c[1] === :in && return _key(c[2], c[3] ? :in : :nin) => build(m, c[4])
  c[1] === :cmp && return _key(c[2], c[3]) => (cte_column(c[4]) ? CTE(String.(split(c[4], '.'))...) : length(c) > 4 ? F(c[4]) + c[5] : F(c[4]))
  return _key(c[1], c[2]) => c[3]
end
function correlated(m, q, pairs)
  h = build(m, q)
  return isempty(pairs) ? h : h.filter([p[1] => OuterRef(p[2]) for p in pairs]...)
end
const _FUNCTIONS = (count = Count, sum = Sum, avg = Avg, max = Max, min = Min, row_number = RowNumber, rank = Rank, dense_rank = DenseRank, lag = Lag, lead = Lead, first_value = FirstValue)
_order(path, descending, nulls) = nulls === :default ? (descending ? "-" : "") * path :
  SQLOrder(path; orientation = descending ? "DESC" : "ASC", nulls = nulls)
function expression(m, e)
  e isa AbstractString && return _path(e)
  is_aggregate(e) && length(e) > 3 && return _FUNCTIONS[e[1]](Case(When(Q(condition(m, e[4])), then = F(_path(e[2])))))
  is_aggregate(e) && return e[3] ? _FUNCTIONS[e[1]](_path(e[2]); distinct = true) : _FUNCTIONS[e[1]](_path(e[2]))
  e[1] === :coalesce && return Coalesce(F(e[2]), Value(e[3]))
  e[1] === :plus && return F(e[2]) + e[3]
  e[1] === :scalar && return Subquery(correlated(m, e[2], e[3]))
  _, kind, path, partition, terms = e
  over = WindowOver(; (isempty(partition) ? () : (:partition_by => partition,))..., (isempty(terms) ? () : (:order_by => [_order(t...) for t in terms],))...)
  return path === nothing ? _FUNCTIONS[kind](; over) : _FUNCTIONS[kind](path; over)
end
# A column as it is, or a part of a date, or a number with one added.
function computed(rng, base, e)
  (e isa AbstractString && rand(rng) < 0.3) || return e
  type = _type(base, e)
  return type === :date ? "$(e)__@$(rand(rng, ("year", "month", "quarter")))" : type === :int ? (:plus, e, rand(rng, 1:3)) : e
end
"The query as a PormG handler, its columns in the order `columns` and its conditions in the order `conditions`."
function build(m, q::Query; columns = eachindex(q.values), conditions = eachindex(q.where))
  h = model(m, q.base).objects
  for (name, body, path, alias, type) in q.ctes; h = h.with(name => build(m, body); join_field = path => alias, join_type = type); end
  for i in conditions; h = h.filter(condition(m, q.where[i])); end
  h = h.values([q.values[i][1] => expression(m, q.values[i][2]) for i in columns]...)
  for c in q.having; h = h.filter(condition(m, c)); end
  isempty(q.order) || (h = h.order_by([_order(t...) for t in q.order]...))
  q.distinct && (h = h.distinct())
  q.limit === N || (h = h.limit(q.limit))
  q.offset === N || (h = h.offset(q.offset))
  return h
end
plain(x) = x === missing ? N : x isa Bool ? x : x isa Integer ? Int(x) : x isa AbstractString ? String(x) : x isa Real ? round(Float64(x); digits = 6) : x
rounded(r) = map(x -> x isa AbstractFloat ? round(x; digits = 6) : x, r)
rows_of(q::Query, list) = [Tuple(plain(r[Symbol(alias)]) for (alias, _) in q.values) for r in list]
# Equal as the query promises it: in order where it has one, and otherwise as the same rows.
same(q::Query, got, want) = isempty(q.order) ? sort(got; by = repr) == sort(map(rounded, want); by = repr) : got == map(rounded, want)

# ── random parts ──────────────────────────────────────────────────────────────────────────────────
"A relation path of `hops` steps from `table`, and the table it ends at. `keep` narrows the steps it may take."
function random_path(rng, table, hops; keep = hop -> true)
  rel = String[]
  for _ in 1:hops
    names = sort!([s for (s, h) in RELATIONS[table] if all(keep, h)])
    isempty(names) && break
    push!(rel, rand(rng, names))
    table = RELATIONS[table][rel[end]][end].table
  end
  return join(rel, "__"), table
end
_dot(rel, column) = isempty(rel) ? String(column) : string(rel, "__", column)
_column(rng, table, type = nothing) = rand(rng, [c for c in COLUMNS[table] if type === nothing || c[2] === type])
random_hops(rng) = rand(rng, (0, 0, 1, 1, 1, 2, 2, 3))

literal(rng, type) = type === :text ? rand(rng, WORDS) : type === :bool ? rand(rng, Bool) : type === :date ? rand(rng, DAYS) : rand(rng) < 0.15 ? rand(rng, 1988:1990) : rand(rng, 0:4)
function random_leaf(rng, path, type)
  op = type === :bool ? rand(rng, (:eq, :eq, :ne, :isnull, :in, :nin)) : type === :text ? rand(rng, (:eq, :ne, :in, :nin, :isnull, :contains, :ncontains, :startswith, :nstartswith, :endswith, :nendswith, :iexact, :icontains, :istartswith, :iendswith)) :
    rand(rng, (:eq, :eq, :ne, :gt, :gte, :lt, :lte, :in, :nin, :isnull, :range, :nrange))
  v = op === :isnull ? rand(rng, Bool) :
    op in (:in, :nin) ? Any[rand(rng) < 0.2 ? N : literal(rng, type) for _ in 1:rand(rng, 1:3)] :
    op in (:range, :nrange) ? sort!([literal(rng, type), literal(rng, type)]) :
    op in (:contains, :ncontains, :startswith, :nstartswith, :endswith, :nendswith, :icontains, :istartswith, :iendswith) ? rand(rng, ("Co", "a", "B", "alba", "o", "_", "%")) :
    op === :eq && rand(rng) < 0.15 ? N : literal(rng, type)
  return (path, op, v)
end
function transformed_leaf(rng, path)
  name = rand(rng, ("year", "year", "month", "day", "quarter", "week_day"))
  number() = name == "year" ? rand(rng, 1988:1990) : name == "quarter" ? rand(rng, 1:4) : name == "month" ? rand(rng, (1, 7, 12)) : rand(rng, 1:7)
  op = rand(rng, (:eq, :ne, :gt, :gte, :lt, :lte, :in, :isnull))
  return ("$(path)__@$name", op, op === :isnull ? rand(rng, Bool) : op === :in ? Any[number(), number()] : number())
end
"A condition on `table`. `paths` are relation paths already in the query, which it mostly uses; `depth` bounds the nesting."
function random_condition(rng, table, paths = [("", table)]; depth = 2, subqueries = true)
  if depth > 0 && rand(rng) < 0.3
    parts = [random_condition(rng, table, paths; depth = depth - 1, subqueries) for _ in 1:rand(rng, 2:3)]
    return (rand(rng, (:or, :or, :and)), parts...)
  end
  rel, at = rand(rng) < 0.65 ? rand(rng, paths) : random_path(rng, table, random_hops(rng))
  column, type, _ = _column(rng, at)
  path = _dot(rel, column)
  type === :date && rand(rng) < 0.5 && return transformed_leaf(rng, path)
  if subqueries && rand(rng) < 0.12
    return rand(rng, Bool) ? random_exists(rng, table) : (:in, _dot(rel, :id), rand(rng, Bool), random_keys(rng, at))
  elseif type !== :bool && rand(rng) < 0.12
    other_rel, other = rand(rng, paths)
    any(c -> c[2] === type, COLUMNS[other]) || ((other_rel, other) = (rel, at))
    c = (:cmp, path, rand(rng, (:eq, :ne, :gt, :lte)), _dot(other_rel, _column(rng, other, type)[1]))
    return type === :int && rand(rng) < 0.4 ? (c..., rand(rng, 1:2)) : c
  end
  return random_leaf(rng, path, type)
end
# The keys of some rows of `table`, read from it or from a table that points at it (where a nullable key gives NULLs).
function random_keys(rng, table)
  from = sort!([(child, column) for ((child, column), (parent, key)) in KEYS if parent === table && key === :id && child !== :link])
  base, column = isempty(from) || rand(rng, Bool) ? (table, :id) : rand(rng, from)
  q = Query(base = base, values = [("k", String(column))], where = Any[random_condition(rng, base; depth = 1, subqueries = false) for _ in 1:rand(rng, 0:2)])
  # a slice of it, in an order where rows that tie have one key
  rand(rng) < 0.25 && (q = changed(q; order = [("k", rand(rng, Bool), rand(rng, (:default, :first, :last)))], limit = rand(rng, 0:3), offset = rand(rng, (nothing, 1))))
  return q
end
function random_exists(rng, table)
  from = sort!([(child, column, key) for ((child, column), (parent, key)) in KEYS if parent === table && child !== :link])
  if isempty(from) || rand(rng) < 0.3        # by a value the two tables share rather than by a key
    base, type = rand(rng, (:driver, :race, :result, :testday)), rand(rng, (:int, :int, :text))
    any(c -> c[2] === type, COLUMNS[base]) || (type = :int)
    any(c -> c[2] === type, COLUMNS[table]) || (type = :int)
    pairs = [(String(_column(rng, base, type)[1]), String(_column(rng, table, type)[1]))]
  else
    base, column, key = rand(rng, from)
    pairs = [(String(column), String(key))]
  end
  q = Query(base = base, values = [("k", "id")], where = Any[random_condition(rng, base; depth = 1, subqueries = false) for _ in 1:rand(rng, 0:2)])
  if rand(rng) < 0.3         # correlate on one more column, across a key on either side
    inner_rel, inner = random_path(rng, base, rand(rng, 0:1); keep = hop -> !hop.outward)
    outer_rel, outer = random_path(rng, table, rand(rng, 0:1); keep = hop -> !hop.outward)
    push!(pairs, (_dot(inner_rel, _column(rng, inner, :int)[1]), _dot(outer_rel, _column(rng, outer, :int)[1])))
  end
  return (:exists, rand(rng, Bool), q, pairs)
end

# Some columns of `base` and of the relations it reaches, and the relation paths they take.
function random_columns(rng, base, n; hops = random_hops)
  paths, values = [("", base)], Tuple{String,Any}[]
  for i in 1:n
    rel, table = rand(rng) < 0.4 ? rand(rng, paths) : random_path(rng, base, hops(rng))
    push!(paths, (rel, table))
    push!(values, ("c$i", _dot(rel, _column(rng, table)[1])))
  end
  return values, unique!(paths)
end
random_base(rng) = rand(rng, (:driver, :driver, :driver, :race, :race, :result, :team, :sponsor, :circuit, :testday))

"`filters`: columns across relations under conditions of every shape, with and without `distinct()`."
function random_filters(rng)
  base = random_base(rng)
  values, paths = random_columns(rng, base, rand(rng, 1:3))
  for i in eachindex(values)
    rand(rng) < 0.15 && (values[i] = (values[i][1], (:coalesce, values[i][2], _type(base, values[i][2]) === :text ? "none" : literal(rng, _type(base, values[i][2])))))
    values[i] = (values[i][1], computed(rng, base, values[i][2]))
  end
  where = Any[random_condition(rng, base, paths) for _ in 1:rand(rng, (0, 1, 1, 2, 2, 3))]
  return Query(; base, values, where, distinct = rand(rng) < 0.35)
end
"`aggregates`: groups, or the one row of a query with no group, under WHERE and HAVING."
function random_aggregates(rng)
  base = random_base(rng)
  values, paths = random_columns(rng, base, rand(rng, 0:2))
  values = Tuple{String,Any}[(alias, computed(rng, base, e)) for (alias, e) in values]
  for i in 1:rand(rng, 1:2)
    rel, table = rand(rng) < 0.7 ? rand(rng, paths) : random_path(rng, base, rand(rng, 0:2))
    push!(paths, (rel, table))
    kind = rand(rng, (:count, :count, :sum, :avg, :max, :min))
    column = _column(rng, table, kind in (:sum, :avg) ? :int : nothing)[1]
    push!(values, ("a$i", (kind, _dot(rel, column), kind in (:count, :sum, :avg) && rand(rng) < 0.3)))
    if rand(rng) < 0.25      # a conditional aggregate, its condition on the aggregated table
      (_, e) = pop!(values)
      c, type, _ = _column(rng, table)
      leaf = random_leaf(rng, _dot(rel, c), type)
      null_test(leaf[2], leaf[3]) && (leaf = (leaf[1], :isnull, false))      # a LEFT join would change which rows there are
      push!(values, ("a$i", (kind, e[2], false, leaf)))
    end
  end
  where = Any[random_condition(rng, base, paths; depth = 1) for _ in 1:rand(rng, 0:2)]
  having = Any[]
  function one()
    alias, (kind, path) = rand(rng, [v for v in values if is_aggregate(v[2])])
    type = kind in (:max, :min) ? _type(base, path) : :int
    op = kind === :count ? rand(rng, (:eq, :gt, :gte, :lt, :ne)) : type === :bool ? rand(rng, (:eq, :isnull)) : rand(rng, (:eq, :gt, :lte, :isnull))
    return (alias, op, op === :isnull ? rand(rng, Bool) : type === :int ? rand(rng, 0:3) : literal(rng, type))
  end
  rand(rng) < 0.5 && push!(having, rand(rng) < 0.4 ? (rand(rng, (:or, :and)), one(), one()) : one())
  return Query(; base, values, where, having)
end

"`subqueries`: conditions through `Exists`, `NotExists`, `@in` and `@nin` over other queries, alone, under an OR and beside plain ones."
function random_subqueries(rng)
  base = random_base(rng)
  values, paths = random_columns(rng, base, rand(rng, 1:2); hops = r -> rand(r, (0, 0, 1)))
  function sub()
    rel, at = rand(rng) < 0.6 ? ("", base) : rand(rng, paths)
    if rand(rng) < 0.5
      c = random_exists(rng, at)
      return (:exists, c[2], changed(c[3]; where = Any[random_condition(rng, c[3].base; depth = 1) for _ in 1:rand(rng, 0:2)]), [(i, _dot(rel, o)) for (i, o) in c[4]])
    end
    return (:in, _dot(rel, :id), rand(rng, Bool), random_keys(rng, at))
  end
  where = Any[rand(rng) < 0.35 ? (rand(rng, (:or, :and)), sub(), random_condition(rng, base, paths; depth = 1)) : sub() for _ in 1:rand(rng, 1:2)]
  rand(rng) < 0.3 && push!(where, random_condition(rng, base, paths; depth = 1))
  if rand(rng) < 0.3        # one value per row from a correlated subquery
    c = random_exists(rng, base)
    kind = rand(rng, (:count, :sum, :max, :min))
    push!(values, ("s", (:scalar, changed(c[3]; values = Tuple{String,Any}[("k", (kind, String(_column(rng, c[3].base, :int)[1]), false))]), c[4])))
  end
  return Query(; base, values, where, distinct = rand(rng) < 0.3)
end
"`ctes`: one or two CTEs, grouped or not, joined LEFT or INNER, their columns projected and filtered."
function random_ctes(rng)
  base = random_base(rng)
  values, paths = random_columns(rng, base, rand(rng, 1:2); hops = r -> rand(r, (0, 0, 1, 2)))
  ctes, where = Any[], Any[]
  for name in ("w", "v")[1:rand(rng, (1, 1, 2))]
    body = rand(rng, Bool) ? random_aggregates(rng) : random_filters(rng)
    key_type = rand(rng, (:int, :int, :text))
    rel, table = random_path(rng, body.base, rand(rng, 0:1))
    any(c -> c[2] === key_type, COLUMNS[table]) || (key_type = :int)
    column = _column(rng, table, key_type)
    body = changed(body; values = Tuple{String,Any}[("k", _dot(rel, column[1])); body.values], having = Any[], distinct = false)
    outer_rel, outer = rand(rng, paths)
    any(c -> c[2] === key_type, COLUMNS[outer]) || ((outer_rel, outer, key_type) = ("", base, key_type))
    any(c -> c[2] === key_type, COLUMNS[outer]) || continue
    push!(ctes, (name, body, _dot(outer_rel, _column(rng, outer, key_type)[1]), "k", rand(rng, ("LEFT", "INNER"))))
    for (alias, e) in rand(rng, body.values, rand(rng, 1:2)); push!(values, ("$name$(length(values))", "$name.$alias")); end
    if rand(rng) < 0.5
      alias, e = rand(rng, body.values)
      type = e isa AbstractString ? _type(body.base, e) : e[1] in (:max, :min, :coalesce) ? _type(body.base, e[2]) : :int
      e isa Tuple && e[1] === :avg || push!(where, random_leaf(rng, "$name.$alias", type))
    end
  end
  rand(rng) < 0.5 && push!(where, random_condition(rng, base, paths; depth = 1, subqueries = false))
  return Query(; base, values, where, ctes, distinct = rand(rng) < 0.3)
end
function _type(base, path)
  rel, column = split_path(path)
  table = base
  for s in segments(rel); table = RELATIONS[table][s][end].table; end
  return only(c[2] for c in COLUMNS[table] if c[1] === column)
end
"`windows`: ranking and offset functions over partitions. NULL placement is always given: a window's default is the engine's."
function random_windows(rng)
  base = random_base(rng)
  values, paths = random_columns(rng, base, rand(rng, 1:2); hops = r -> rand(r, (0, 1, 1, 2)))
  for i in 1:rand(rng, 1:2)
    kind = rand(rng, (:row_number, :rank, :dense_rank, :lag, :lead, :first_value))
    to_one = all(p -> _is_to_one(base, p[1]), paths)
    kind in (:row_number, :lag, :lead, :first_value) && !to_one && (kind = rand(rng, (:rank, :dense_rank)))
    term() = ((rel, t) = rand(rng, paths); (_dot(rel, _column(rng, t)[1]), rand(rng, Bool), rand(rng, (:first, :last))))
    terms = Any[term() for _ in 1:rand(rng, 1:2)]
    unique!(first, terms)
    kind in (:row_number, :lag, :lead, :first_value) && (filter!(t -> t[1] != "id", terms); push!(terms, ("id", rand(rng, Bool), :last)))
    partition = rand(rng) < 0.5 ? String[((rel, t) = rand(rng, paths); _dot(rel, _column(rng, t)[1]))] : String[]
    rel, t = rand(rng, paths)
    path = kind in (:row_number, :rank, :dense_rank) ? nothing : _dot(rel, _column(rng, t)[1])
    push!(values, ("n$i", (:window, kind, path, partition, terms)))
  end
  where = Any[random_condition(rng, base, paths; depth = 1, subqueries = false) for _ in 1:rand(rng, (0, 0, 1))]
  return Query(; base, values, where)
end
function _is_to_one(base, rel)
  for s in segments(rel)
    any(h -> h.many, RELATIONS[base][s]) && return false
    base = RELATIONS[base][s][end].table
  end
  return true
end
"`slices`: an ordering over every projected column, so that rows that tie are the same row, and a slice of it."
function random_slices(rng)
  q = rand(rng) < 0.25 ? changed(random_aggregates(rng); having = Any[]) : random_filters(rng)
  order = shuffle(rng, [(alias, rand(rng, Bool), rand(rng, (:default, :default, :first, :last))) for (alias, _) in q.values])
  return changed(q; order, limit = rand(rng, (nothing, 0, 1, 2, 3, 50)), offset = rand(rng, (nothing, nothing, 0, 1, 2, 50)))
end

# ── running it ────────────────────────────────────────────────────────────────────────────────────
struct Target
  m::Module
  key::String
  pool::Any
  link::String                    # the table PormG names for `Driver.sponsors`, and its two columns
  columns::Tuple{String,String}
end
run_sql(t::Target, sql) = PormG.ConnectionPool.fetch(t.pool, sql)
"The models of `mod` bound to the connection `key`, with their tables created again."
target(mod::Symbol, key::String) = Base.invokelatest(_target, define(mod, key), key)
function _target(m::Module, key::String)
  relation = PormG.Models.get_many_to_many_relation(m.Driver, "sponsors")
  t = Target(m, key, PormG.config[key].connections, relation.through_table, (relation.owner_column, relation.related_column))
  for table in reverse(ORDER); run_sql(t, "DROP TABLE IF EXISTS $(table_name(t, table))"); end
  # Two tables by hand: the link table PormG names has no model, and a key to a text column is created as a BIGINT.
  for table in ORDER; table in (:link, :contract) || PormG.Migrations.ensure_table!(model(m, table), key; force = true); end
  id = t.pool isa PormG.PormGSQLite ? "INTEGER PRIMARY KEY" : t.pool isa PormG.PormGPostgres ? "BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY" :
       "BIGINT AUTO_INCREMENT PRIMARY KEY"
  options = t.pool isa Union{PormG.PormGSQLite,PormG.PormGPostgres} ? "" : " ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_bin"
  # As a table constraint: MySQL reads one written beside the column and ignores it.
  refers(column, table, to = "id") = "FOREIGN KEY ($column) REFERENCES $(table_name(t, table)) ($(PormG.Models.model_column(model(m, table), to))) ON DELETE CASCADE"
  run_sql(t, "CREATE TABLE $(t.link) (id $id, $(t.columns[1]) BIGINT NOT NULL, $(t.columns[2]) BIGINT NOT NULL, " *
             "$(refers(t.columns[1], :driver)), $(refers(t.columns[2], :sponsor)))$options")
  run_sql(t, "CREATE TABLE $(table_name(t, :contract)) (id BIGINT PRIMARY KEY, worth INTEGER, driver BIGINT NOT NULL, sponsor VARCHAR(40), " *
             "$(refers("driver", :driver)), $(refers("sponsor", :sponsor, "name")))$options")
  return t
end
drop_tables(t::Target) = for table in reverse(ORDER); run_sql(t, "DROP TABLE IF EXISTS $(table_name(t, table))"); end
table_name(t::Target, table) = table === :link ? t.link : PormG.Models.model_table_name(model(t.m, table))
_sql(x) = x === N ? "NULL" : x isa Bool ? (x ? "TRUE" : "FALSE") : x isa Integer ? string(x) : "'$x'"
function fill!(t::Target, tables::Tables)
  for table in reverse(ORDER); run_sql(t, "DELETE FROM $(table_name(t, table))"); end
  for table in ORDER
    isempty(tables[table]) && continue
    names = [c[1] for c in COLUMNS[table]]
    sql = table === :link ? t.columns : [PormG.Models.model_column(model(t.m, table), String(n)) for n in names]
    rows = join(["(" * join([_sql(r[n]) for n in names], ", ") * ")" for r in tables[table]], ", ")
    run_sql(t, "INSERT INTO $(table_name(t, table)) ($(join(sql, ", "))) VALUES $rows")
  end
end
# Named, so that what is stored is read the same way whatever a row with no `values()` holds (`families/crossed_names.jl` checks those).
every_column(h, table) = h.values([String(c[1]) for c in COLUMNS[table]]...)
"Every table as the database holds it, its rows by key."
function stored(t::Target)
  tables = Tables()
  for table in ORDER
    names = [c[1] for c in COLUMNS[table]]
    # the link table has no model, so its pairs are read from the sponsors, by the plain many-to-many
    rows = table === :link ? [Dict(:driver => r[:drivers__id], :sponsor => r[:id]) for r in t.m.Sponsor.objects.values("id", "drivers__id").list(:dict)] :
           every_column(model(t.m, table).objects, table).list(:dict)
    tables[table] = sort!([Row(n => plain(r[n]) for n in names) for r in rows]; by = r -> Tuple(r[n] for n in names if n in (:id, :driver, :sponsor)))
  end
  return tables
end

# What a call gave: its value, or why it gave none. A refusal is PormG's own error, raised before the database saw anything; an
# error the database raised for a statement PormG sent, or one that is not PormG's, is a finding.
struct Refused; why::String; end
struct Broken; why::String; end
function attempt(f)
  try
    return f()
  catch e
    e isa InterruptException && rethrow()
    why = first(replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "", r"\s+" => " "), 400)
    # MySQL's error 1093: an update or a delete whose filter leads back into the table it writes. Documented, and nothing is written.
    e isa PormG.StatementError && occursin("specify target table", sprint(showerror, e.cause)) && return Refused("MySQL error 1093")
    return e isa PormG.PormGError && !(e isa PormG.DatabaseError) ? Refused("$(nameof(typeof(e))): $why") : Broken("$(nameof(typeof(e))): $why")
  end
end
reason(r::Refused) = first(replace(r.why, r"'[^']*'|\"[^\"]*\"|`[^`]*`" => "_", r"\b[a-z_]+__[a-z_@]+\b" => "_", r"\b[0-9]+\b" => "#"), 110)

"""
The findings of one read, `(check, got, want)` each, and whether PormG accepted it: the rows against `answer`, in several orders of
the columns and the conditions; `count()` and `exists()` against the rows; and the handler as it was before the query ran.
"""
function check_read(t::Target, q::Query, tables::Tables, rng = MersenneTwister(1))
  found = Tuple{String,Any,Any}[]
  want = answer(q, tables)
  orders = [(eachindex(q.values), eachindex(q.where)), (reverse(eachindex(q.values)), reverse(eachindex(q.where))), (randperm(rng, length(q.values)), randperm(rng, length(q.where)))]
  h = attempt(() -> build(t.m, q))
  h isa Broken && return ([("build", h.why, "a handler or a refusal")], false, "")
  h isa Refused && return (found, false, reason(h))
  before = sprint(show, h) * repr(attempt(() -> h.list(show_query = :params)))
  got = attempt(() -> rows_of(q, h.list()))
  after = sprint(show, h) * repr(attempt(() -> h.list(show_query = :params)))
  before == after || push!(found, ("handler unchanged", after, before))
  for (columns, conditions) in orders[2:end]
    other = attempt(() -> rows_of(q, build(t.m, q; columns, conditions).list()))
    if (other isa Refused) != (got isa Refused)
      push!(found, ("the order decides the refusal", other isa Refused ? other.why : "accepted", got isa Refused ? got.why : "accepted"))
    elseif other isa Broken
      push!(found, ("list", other.why, want))
    elseif !(other isa Refused) && !same(q, other, want)
      push!(found, ("list, other order", other, want))
    end
  end
  got isa Broken && return ([("list", got.why, want); found], false, "")
  got isa Refused && return (found, false, reason(got))
  same(q, got, want) || push!(found, ("list", got, want))
  for (name, f, wanted) in (("count", () -> build(t.m, q).count(), length(want)), ("exists", () -> build(t.m, q).exists(), !isempty(want)))
    r = attempt(f)
    r isa Refused || r == wanted || push!(found, (name, r isa Broken ? r.why : r, wanted))
  end
  path = isempty(q.values) ? "" : q.values[1][2]
  if path isa AbstractString && !cte_column(path) && isempty(q.ctes) && isempty(q.order) && !q.distinct && q.limit === N && q.offset === N &&
     !any(v -> is_aggregate(v[2]) || is_window(v[2]), q.values)   # the terminals that compute over the filtered rows, by the first column
    only_path(values) = answer(changed(q; values = Tuple{String,Any}[values...]), tables)
    cells = [x for (x,) in only_path([("k", path)]) if x !== N]
    filtered() = foldl((h, c) -> h.filter(condition(t.m, c)), q.where; init = model(t.m, q.base).objects)
    wanted = rounded(only(only_path([("n", (:count, path, false)), ("x", (:max, path, false))])))
    for (name, f, value) in (("count(column)", () -> filtered().count(path), length(cells)), ("count(column; distinct)", () -> filtered().count(path; distinct = true), length(unique(cells))),
                             ("aggregate()", () -> (r = filtered().aggregate("n" => Count(path), "x" => Max(path)); (plain(r.n), plain(r.x))), wanted))
      r = attempt(f)
      r isa Refused || r == value || push!(found, (name, r isa Broken ? r.why : r, value))
    end
  end
  if !isempty(q.order)   # the terminals that take one row
    whole = changed(q; limit = nothing, offset = nothing)
    row(f) = attempt(() -> (r = f(); r === nothing ? N : only(rows_of(q, [r]))))
    flipped = changed(whole; order = [(a, !d, n === :first ? :last : n === :last ? :first : n) for (a, d, n) in q.order])
    cases = Any[("first", () -> build(t.m, q).first(), want), ("last", () -> build(t.m, whole).last(), answer(flipped, tables))]
    plain_terms = all(x -> x[3] === :default, q.order)
    plain_terms && push!(cases, ("earliest", () -> build(t.m, changed(whole; order = empty(q.order))).earliest([_order(x...) for x in q.order]...), answer(whole, tables)),
                         ("latest", () -> build(t.m, changed(whole; order = empty(q.order))).latest([_order(x...) for x in q.order]...), answer(flipped, tables)))
    for (name, f, rows) in cases
      r = row(f)
      if isempty(rows)
        ok = r === N || (r isa Refused && startswith(r.why, "DoesNotExist")) || (r isa Refused && !startswith(r.why, "DoesNotExist"))
        ok || push!(found, (name, r isa Broken ? r.why : r, "no row"))
      elseif r isa Refused
        startswith(r.why, "DoesNotExist") && push!(found, (name, r.why, rounded(rows[1])))
      elseif r isa Broken || r != rounded(rows[1])
        push!(found, (name, r isa Broken ? r.why : r, rounded(rows[1])))
      end
    end
  end
  return (found, true, "")
end

# ── writes ────────────────────────────────────────────────────────────────────────────────────────
# One write, by `kind`:
#   :update, :delete    the rows of `q`; `sets` holds `(column, value)`, `(column, :plus, column, number)` and, from a to-one
#                       relation, `(column, :from, path)`; `(column, :case, condition, value, other value)` is a `Case`
#   :save, :bulk_update the rows of `q` read, their columns set to the `(column, value)` of `sets`, and written back
#   :update_or_create, :get_or_create   `row` is `(lookup, value)`, `sets` the defaults
#   :add, :remove, :set, :clear         the links of row `row` of `q.base` (`:driver` or `:sponsor`), to the keys `sets`
Base.@kwdef struct Write
  kind::Symbol
  q::Query
  row::Any = nothing
  sets::Vector{Any} = Any[]
end
copied(tables::Tables) = Tables(k => Row[copy(r) for r in v] for (k, v) in tables)

"What the write leaves in every table, and what it returns."
function written(w::Write, before::Tables)
  tables = copied(before)
  base = tables[w.q.base]
  if w.kind in (:update, :delete, :save, :bulk_update)
    ids = Set(only(r) for r in answer(changed(w.q; values = Tuple{String,Any}[("k", "id")]), before))
    if w.kind === :delete
      counts = Dict{Symbol,Int}()
      remove!(tables, w.q.base, ids, counts)
      return tables, (sum(values(counts); init = 0), Dict(k => v for (k, v) in counts if v > 0))
    end
    plan = Plan(w.q.base, Join[])
    for s in w.sets; s[2] === :from && reach!(plan, split_path(s[3])[1]); end
    related = Dict(row[1][:id] => row for row in joined(plan, before))
    for (r, old) in zip(base, before[w.q.base]), s in w.sets
      r[:id] in ids || continue
      r[s[1]] = s[2] === :case ? (holds(plan, before, related[r[:id]], s[3]) === true ? s[4] : s[5]) : s[2] === :from ? cell(plan, related[r[:id]], s[3]) : length(s) == 2 ? s[2] : old[s[3]] === N ? N : old[s[3]] + s[4]   # every right side reads the row as it was
    end
    return tables, w.kind === :update ? length(ids) : nothing
  elseif w.kind in (:update_or_create, :get_or_create)
    column, value = w.row
    i = findfirst(r -> r[column] == value, base)
    if i === N
      push!(base, merge(Row(c[1] => N for c in COLUMNS[w.q.base]), Row(column => value), Row(c => v for (c, v) in w.sets)))
    elseif w.kind === :update_or_create
      for (c, v) in w.sets; base[i][c] = v; end
    end
    return tables, i === N
  end
  near, far = w.q.base === :driver ? (:driver, :sponsor) : (:sponsor, :driver)
  links = tables[:link]
  has(id) = any(r -> r[near] == w.row && r[far] == id, links)
  ids = unique(w.sets)
  returned = nothing
  if w.kind === :set
    added, removed = count(!has, ids), count(r -> r[near] == w.row && !(r[far] in ids), links)
    returned = (added = added, removed = removed)
  end
  w.kind === :clear && filter!(r -> r[near] != w.row, links)
  w.kind === :set && filter!(r -> r[near] != w.row || r[far] in ids, links)
  w.kind === :remove && filter!(r -> !(r[near] == w.row && r[far] in ids), links)
  w.kind in (:add, :set) && append!(links, [Row(near => w.row, far => id) for id in ids if !has(id)])
  return tables, returned
end
# A delete takes its CASCADE children with it and sets its SET_NULL keys to NULL. The link rows PormG names go uncounted.
function remove!(tables, table, ids, counts)
  isempty(ids) && return
  gone = [r for r in tables[table] if r[:id] in ids]
  n = length(gone)
  counts[table] = get(counts, table, 0) + n
  filter!(r -> !(r[:id] in ids), tables[table])
  for ((child, column), (parent, key, rule)) in KEYS
    parent === table || continue
    values = Set(r[key] for r in gone)
    if child === :link
      filter!(r -> !(r[column] in values), tables[:link])
    elseif rule === :cascade
      remove!(tables, child, Set(r[:id] for r in tables[child] if r[column] in values), counts)
    else
      for r in tables[child]; r[column] in values && (r[column] = N); end
    end
  end
end

"The write, run. Its value is comparable with `written`'s."
function run_write(t::Target, w::Write)
  m, table = t.m, w.q.base
  if w.kind in (:update, :delete)
    h = model(m, table).objects
    for c in w.q.where; h = h.filter(condition(m, c)); end
    if w.kind === :delete
      total, counts = h.delete()
      names = Dict(table_name(t, x) => x for x in ORDER)
      return (Int(total), Dict(names[String(k)] => Int(v) for (k, v) in counts if v > 0))
    end
    return Int(h.update([String(s[1]) => (length(s) == 2 ? s[2] : s[2] === :case ? Case(When(Q(condition(m, s[3])), then = Value(s[4])), default = Value(s[5])) :
                                         s[2] === :from ? F(s[3]) : F(String(s[3])) + s[4]) for s in w.sets]...))
  elseif w.kind in (:save, :bulk_update)
    h = model(m, table).objects
    for c in w.q.where; h = h.filter(condition(m, c)); end
    rows = every_column(h, table).distinct().list()
    for row in rows, (c, v) in w.sets; setproperty!(row, c, v === N ? missing : v); end
    if w.kind === :save
      foreach(row -> row.save(), rows)
    elseif !isempty(rows)
      table_of = (; :id => [row[:id] for row in rows], (c => fill(v === N ? missing : v, length(rows)) for (c, v) in w.sets)...)
      PormG.bulk_update(model(m, table).objects, table_of; columns = [String(c) for (c, _) in w.sets], match_on = ["id"])
    end
    return nothing
  elseif w.kind in (:update_or_create, :get_or_create)
    defaults = [String(c) => v for (c, v) in w.sets]
    _, created = getproperty(model(m, table).objects, w.kind)(String(w.row[1]) => w.row[2]; defaults)
    return created
  end
  row = every_column(model(m, table).objects, table).get("id" => w.row)
  manager = getproperty(row, table === :driver ? :sponsors : :drivers)
  r = getproperty(manager, w.kind)(w.sets...)
  return w.kind === :set ? (added = Int(r.added), removed = Int(r.removed)) : nothing
end
function random_write(rng, tables::Tables)
  kind = rand(rng, (:update, :update, :update, :delete, :delete, :delete, :save, :bulk_update, :update_or_create, :get_or_create, :add, :remove, :set, :clear))
  if kind in (:update, :delete, :save, :bulk_update)
    base = rand(rng, (:driver, :driver, :driver, :race, :result, :testday, :team, :sponsor, :sponsor, :circuit, :license, :note, :contract))
    _, paths = random_columns(rng, base, rand(rng, 1:2))
    q = Query(; base, values = Tuple{String,Any}[("k", "id")], where = Any[random_condition(rng, base, paths) for _ in 1:rand(rng, 1:2)])
    kind === :delete && return Write(; kind, q)
    sets = Any[]
    for (c, type, nullable) in shuffle(rng, COLUMNS[base])
      (c === :id || haskey(KEYS, (base, c)) || (base, c) in ((:sponsor, :name), (:driver, :number)) || length(sets) == 2) && continue
      number = filter(x -> x[2] === :int && !haskey(KEYS, (base, x[1])) && (nullable || !x[3]), COLUMNS[base])
      if kind === :update && rand(rng) < 0.2     # from the row a key points at; a key that may be NULL needs a filter that says it is not
        names = sort!([s for (s, hops) in RELATIONS[base] if !hops[1].outward])
        if !isempty(names)
          rel = rand(rng, names)
          same = [x for x in COLUMNS[RELATIONS[base][rel][1].table] if x[2] === type && (nullable || !x[3])]
          if !isempty(same)
            push!(sets, (c, :from, _dot(rel, rand(rng, same)[1])))
            push!(q.where, (rel, :isnull, false))
            continue
          end
        end
      end
      if kind === :update && rand(rng) < 0.2
        on, its, _ = rand(rng, [x for x in COLUMNS[base] if !haskey(KEYS, (base, x[1]))])
        push!(sets, (c, :case, random_leaf(rng, String(on), its), literal(rng, type), literal(rng, type)))
        continue
      end
      push!(sets, kind === :update && type === :int && rand(rng, Bool) ? (c, :plus, rand(rng, number)[1], rand(rng, 1:3)) : (c, nullable && rand(rng) < 0.3 ? N : literal(rng, type)))
    end
    return Write(; kind, q, sets)
  elseif kind in (:update_or_create, :get_or_create)
    q = Query(base = :sponsor, values = Tuple{String,Any}[("k", "id")])
    budget = rand(rng) < 0.2 ? N : rand(rng, 0:5)
    lookup = (:id, rand(rng, 1:6))
    taken = [r[:name] for r in tables[:sponsor]]
    free = setdiff(WORDS, taken)
    old = findfirst(r -> r[:id] == lookup[2], tables[:sponsor])
    name = old === N ? (isempty(free) ? "Zolder" : rand(rng, free)) : tables[:sponsor][old][:name]
    return Write(; kind, q, row = lookup, sets = Any[(:name, name), (:budget, budget)])
  end
  base, far = rand(rng, ((:driver, :sponsor), (:sponsor, :driver)))
  keys = [r[:id] for r in tables[far]]
  sets = kind === :clear ? Any[] : Any[rand(rng, keys) for _ in 1:rand(rng, kind === :set ? (0:3) : (1:3))]
  return Write(; kind, q = Query(base = base, values = Tuple{String,Any}[("k", "id")]), row = rand(rng, tables[base])[:id], sets)
end
"The findings of one write over `tables`, which the database holds: every table afterwards, and what the call returned."
function check_write(t::Target, w::Write, tables::Tables)
  want, returned = written(w, tables)
  got = attempt(() -> run_write(t, w))
  after = stored(t)
  if got isa Refused
    return after == stored_form(tables) ? (Tuple{String,Any,Any}[], false, reason(got)) : ([("a refused write changed rows", differs(after, stored_form(tables)), got.why)], false, "")
  end
  found = Tuple{String,Any,Any}[]
  got isa Broken && return ([(string(w.kind), got.why, returned)], false, "")
  after == stored_form(want) || push!(found, ("$(w.kind): the tables", differs(after, stored_form(want))...))
  got == returned || push!(found, ("$(w.kind): the value", got, returned))
  return (found, true, "")
end
stored_form(tables) = Tables(k => sort!([Row(c[1] => r[c[1]] for c in COLUMNS[k]) for r in v]; by = r -> Tuple(r[n] for n in first.(COLUMNS[k]) if n in (:id, :driver, :sponsor))) for (k, v) in tables)
function differs(a, b)
  tables = [k for k in ORDER if a[k] != b[k]]
  return Dict(k => a[k] for k in tables), Dict(k => b[k] for k in tables)
end
smaller(w::Write) = [[Write(w.kind, q, w.row, w.sets) for q in smaller(w.q) if length(q.values) == 1 && !isempty(q.where)];
                     [Write(w.kind, w.q, w.row, _without(w.sets, i)) for i in eachindex(w.sets) if length(w.sets) > 1]]

# ── a relation prefetched, and the typed read ─────────────────────────────────────────────────────
"""
`prefetch`: the accessor of every row answers the same with `prefetch_related` and without, and as the rows say. `q` is
`(base, accessor, conditions of the related query)`.
"""
function random_prefetch(rng)
  base = rand(rng, (:driver, :driver, :driver, :race, :team, :sponsor, :circuit, :result))
  names = sort!([s for (s, h) in RELATIONS[base] if h[1].many])
  name = rand(rng, names)
  related = RELATIONS[base][name][end].table
  where = Any[random_condition(rng, related; depth = 1, subqueries = false) for _ in 1:rand(rng, (0, 0, 1))]
  return (; base, name, where, outer = Any[random_condition(rng, base; depth = 1, subqueries = false) for _ in 1:rand(rng, (0, 1))])
end
function check_prefetch(t::Target, q, tables::Tables)
  related = RELATIONS[q.base][q.name][end].table
  hops = RELATIONS[q.base][q.name]
  narrowed() = foldl((h, c) -> h.filter(condition(t.m, c)), q.where; init = model(t.m, related).objects)
  function outer()
    h = foldl((h, c) -> h.filter(condition(t.m, c)), q.outer; init = model(t.m, q.base).objects)
    return h.values(unique(["id", String(hops[1].from)])...).order_by("id")     # the accessor reads the column its key names
  end
  keys = attempt(() -> [Int(r[:id]) for r in outer().list()])
  keys isa Broken && return ([("the rows", keys.why, "")], false, "")
  keys isa Refused && return (Tuple{String,Any,Any}[], false, reason(keys))
  kept = Dict{Int,Int}()       # related key => how many times the related query returns it
  for (id,) in answer(Query(base = related, values = Tuple{String,Any}[("k", "id")], where = q.where), tables); kept[id] = 1; end
  function wanted(id, rows)
    for (i, hop) in enumerate(hops)
      from = i == 1 ? [only(r[hop.from] for r in tables[q.base] if r[:id] == id)] : [r[hop.from] for r in rows]
      rows = [r for x in from if x !== N for r in tables[hop.table] if r[hop.to] == x]
    end
    # once each, also when the link table holds the pair twice: the accessor asks with `IN` (Django repeats the row)
    return sort!(unique!([r[:id] for r in rows if haskey(kept, r[:id])]))
  end
  want = [(id, wanted(id, Row[])) for id in keys]
  found = Tuple{String,Any,Any}[]
  read(list) = [(Int(r[:id]), sort!([Int(x[:id]) for x in getproperty(r, Symbol(q.name)).all().list()])) for r in list]
  cases = Any[("prefetch", () -> read((isempty(q.where) ? outer().prefetch_related(q.name) : outer().prefetch_related(q.name => narrowed())).list()))]
  if isempty(q.where)
    push!(cases, ("accessor", () -> read(outer().list())))
    push!(cases, ("prefetch, count", () -> [(Int(r[:id]), getproperty(r, Symbol(q.name)).all().count()) for r in outer().prefetch_related(q.name).list()]))
  end
  why = ""
  for (name, f) in cases
    got = attempt(f)
    got isa Refused && (why = reason(got); continue)
    expected = name == "prefetch, count" ? [(id, length(ids)) for (id, ids) in want] : want
    got isa Broken ? push!(found, (name, got.why, expected)) : got == expected || push!(found, (name, got, expected))
  end
  return (found, isempty(why), why)
end

"`typed`: `list(T)` over a `NamedTuple` type of the projected columns gives the rows of `list()`."
random_typed(rng) = (q = rand(rng, (random_filters, random_aggregates, random_subqueries, random_ctes, random_windows))(rng); q)
function check_typed(t::Target, q::Query, tables::Tables)
  rows = attempt(() -> build(t.m, q).list(:dict))
  rows isa Refused && return (Tuple{String,Any,Any}[], false, reason(rows))
  rows isa Broken && return ([("list(:dict)", rows.why, "")], false, "")
  names = Tuple(Symbol(v[1]) for v in q.values)
  isempty(rows) && return (Tuple{String,Any,Any}[], true, "")
  T = NamedTuple{names, Tuple{(Union{Nothing,(unique!([typeof(r[n]) for r in rows if r[n] !== missing && r[n] !== nothing]))...} for n in names)...}}
  all(n -> length(unique!([typeof(r[n]) for r in rows if r[n] !== missing && r[n] !== nothing])) == 1, names) || return (Tuple{String,Any,Any}[], false, "a column with no value, or of two types")
  got = attempt(() -> [Tuple(plain(r[n]) for n in names) for r in build(t.m, q).list(T)])
  got isa Refused && return (Tuple{String,Any,Any}[], false, reason(got))
  want = [Tuple(plain(r[n]) for n in names) for r in rows]
  got isa Broken && return ([("list(T)", got.why, want)], false, "")
  return (sort(got; by = repr) == sort(want; by = repr) ? Tuple{String,Any,Any}[] : [("list(T)", got, want)], true, "")
end

# ── making a failing query small ──────────────────────────────────────────────────────────────────
_without(v, i) = [v[j] for j in eachindex(v) if j != i]
function smaller_conditions(c)
  out = Any[]
  if c[1] in (:and, :or)
    append!(out, c[2:end])
    length(c) > 3 && append!(out, [(c[1], _without(collect(c[2:end]), i)...) for i in 1:length(c)-1])
    for i in 2:length(c), s in smaller_conditions(c[i]); push!(out, (c[1:i-1]..., s, c[i+1:end]...)); end
  elseif c[1] === :exists
    append!(out, [(:exists, c[2], changed(c[3]; where = _without(c[3].where, i)), c[4]) for i in eachindex(c[3].where)])
  elseif c[1] === :in
    append!(out, [(:in, c[2], c[3], changed(c[4]; where = _without(c[4].where, i))) for i in eachindex(c[4].where)])
  elseif c[3] isa Vector && length(c[3]) > 1 && c[2] in (:in, :nin)
    append!(out, [(c[1], c[2], _without(c[3], i)) for i in eachindex(c[3])])
  end
  return out
end
function smaller(q::Query)
  out = Query[]
  for i in eachindex(q.where)
    push!(out, changed(q; where = _without(q.where, i)))
    for c in smaller_conditions(q.where[i]); push!(out, changed(q; where = Any[q.where[1:i-1]; [c]; q.where[i+1:end]])); end
  end
  for i in eachindex(q.values)
    alias = q.values[i][1]
    length(q.values) > 1 && !any(t -> t[1] == alias, q.order) && !any(c -> c[1] == alias, q.having) && push!(out, changed(q; values = _without(q.values, i)))
  end
  for i in eachindex(q.having); push!(out, changed(q; having = _without(q.having, i))); end
  for i in eachindex(q.order); q.limit === N && q.offset === N && push!(out, changed(q; order = _without(q.order, i))); end
  for i in eachindex(q.ctes)
    name, body, rest... = q.ctes[i]
    used(x) = occursin("\"$name.", repr(x))
    any(used, (q.values, q.where)) || push!(out, changed(q; ctes = _without(q.ctes, i)))
    for b in smaller(body)
      all(a -> any(v -> v[1] == a, b.values), [rest[2]; [String(m[1]) for m in eachmatch(Regex("\"$name\\.(\\w+)\""), repr((q.values, q.where)))]]) &&
        push!(out, changed(q; ctes = Any[q.ctes[1:i-1]; [(name, b, rest...)]; q.ctes[i+1:end]]))
    end
  end
  q.distinct && push!(out, changed(q; distinct = false))
  q.offset === N || push!(out, changed(q; offset = nothing))
  q.limit === N || push!(out, changed(q; limit = nothing))
  return out
end
function smaller(tables::Tables)
  out = Tables[]
  for table in reverse(ORDER), row in tables[table]
    any(((child, column), (parent, key, _))::Pair -> parent === table && any(r -> r[column] == row[key], tables[child]), KEYS) && continue
    push!(out, Tables(k => (k === table ? filter(r -> r !== row, v) : v) for (k, v) in tables))
  end
  return out
end
"The smallest query and tables for which `fails(q, tables)` still holds, by dropping one part at a time."
function shrink(fails, q, tables; seconds = 60)
  stop = time() + seconds
  while time() < stop
    i = findfirst(x -> fails(x, tables), smaller(q))
    i === N && break
    q = smaller(q)[i]
  end
  while time() < stop
    i = findfirst(x -> fails(q, x), smaller(tables))
    i === N && break
    tables = smaller(tables)[i]
  end
  return q, tables
end

function show_tables(tables::Tables)
  for table in ORDER
    isempty(tables[table]) && continue
    names = [c[1] for c in COLUMNS[table]]
    println("    ", table, "(", join(names, ", "), ") ", join(["(" * join([something(r[n], "NULL") for n in names], ", ") * ")" for r in tables[table]], " "))
  end
end


# ── families in files of their own ────────────────────────────────────────────────────────────────
# A family in `families/<name>.jl` registers itself here, and both runners find it by its name. What it gives:
#   target(mod, key)                the models defined and bound to `key`, and their tables made;
#   tables(rng), fill(t, tables)    random rows, and the database filled with them;
#   random(rng, tables)             a query or a write, as a `NamedTuple`;
#   check(t, q, tables)             `(findings, accepted, reason)`, as `check_write`; a finding is `(name, got, want)`;
#   refill                          whether `q` changes rows, so the tables are filled again before the next;
#   drop(t), sample                 the tables dropped, and how many queries the fixed-seed sample runs.
const FAMILIES = Dict{Symbol,NamedTuple}()
let folder = joinpath(@__DIR__, "families")
  isdir(folder) && foreach(include, filter(endswith(".jl"), sort!(readdir(folder; join = true))))
end
end
