# The tables, the answers and the random queries of #2067: an `on(…)` condition on a join that two paths share. Read by the
# unit file (`test_on_shared_join_2067.jl`, on SQLite) and by the integration file (`test_on_shared_join.jl`, on each engine).
#
# `answer` works the rows out in Julia, by nested loops over the rows below, from the rule the documentation states
# (`docs/src/read/custom_joins.md`). It never reads what PormG renders.
#
# `Driver.races` goes through `Result`, whose own reverse key is `Driver.results`, so `races__…` and `results__…` share a join.
# `Driver.tests` goes through `Testday`, whose two keys are nullable. `Driver.teams` goes through `Result` as well.
# `Driver.mentors` relates drivers to drivers. A query can also declare a `cjoin` link from its `id` over the columns of a
# reverse key (`Result`'s, `License`'s), which shares that key's join.
module OnShapes2067

using PormG
using Random
using PormG.QueryBuilder: F, Q, Qor, Case, When, Exists, OuterRef
using PormG.Functions: Coalesce, RowNumber, WindowOver
import PormG.Models

function define(mod::Symbol, key::String)
  @eval Main module $mod
  import PormG.Models
  Circuit = Models.Model("pormg_os_circuit", id = Models.IDField(generated = false), name = Models.CharField(max_length = 40))
  Team = Models.Model("pormg_os_team", id = Models.IDField(generated = false), name = Models.CharField(max_length = 40))
  Race = Models.Model("pormg_os_race", id = Models.IDField(generated = false), year = Models.IntegerField(),
    name = Models.CharField(max_length = 40), circuit = Models.ForeignKey(Circuit, related_name = "races"))
  Driver = Models.Model("pormg_os_driver", id = Models.IDField(generated = false), surname = Models.CharField(max_length = 40),
    wins = Models.IntegerField(default = 0),
    races = Models.ManyToManyField(Race, through = "Result", related_name = "drivers"),
    teams = Models.ManyToManyField(Team, through = "Result", related_name = "racers"),
    tests = Models.ManyToManyField(Race, through = "Testday", related_name = "testers"),
    mentors = Models.ManyToManyField("Driver", through = "Mentoring", source_field = "pupil", target_field = "mentor", related_name = "pupils"))
  Result = Models.Model("pormg_os_result", id = Models.IDField(generated = false),
    driver = Models.ForeignKey(Driver, related_name = "results"), race = Models.ForeignKey(Race, related_name = "results"),
    team = Models.ForeignKey(Team, related_name = "results"), position = Models.IntegerField())
  Testday = Models.Model("pormg_os_testday", id = Models.IDField(generated = false),
    driver = Models.ForeignKey(Driver, related_name = "testdays", null = true),
    race = Models.ForeignKey(Race, related_name = "testdays", null = true), laps = Models.IntegerField())
  Mentoring = Models.Model("pormg_os_mentoring", id = Models.IDField(generated = false),
    pupil = Models.ForeignKey(Driver, related_name = "lessons"), mentor = Models.ForeignKey(Driver, related_name = "teachings"),
    season = Models.IntegerField())
  License = Models.Model("pormg_os_license", id = Models.IDField(generated = false),
    driver = Models.OneToOneField(Driver, related_name = "license"), points = Models.IntegerField())
  Models.@models Circuit Team Race Driver Result Testday Mentoring License
  end
  m = Base.invokelatest(getglobal, Main, mod)
  Base.invokelatest(PormG.Models.set_models, m, key)
  return m
end

const TABLES = ("pormg_os_license", "pormg_os_mentoring", "pormg_os_testday", "pormg_os_result", "pormg_os_driver", "pormg_os_race", "pormg_os_team",
                "pormg_os_circuit")
const N = nothing
# table => (columns, rows)
const ROWS = Dict(
  :circuit => ((:id, :name), [(1, "Interlagos"), (2, "Suzuka")]),
  :team => ((:id, :name), [(1, "McLaren"), (2, "Williams")]),
  :race => ((:id, :year, :name, :circuit), [(1, 1988, "Japan", 2), (2, 1990, "Japan", 2), (3, 1991, "Brazil", 1), (4, 1994, "Brazil", 1)]),
  :driver => ((:id, :surname, :wins), [(1, "Senna", 0), (2, "Prost", 0), (3, "Mansell", 0), (4, "Nobody", 0)]),
  :result => ((:id, :driver, :race, :team, :position), [(1, 1, 1, 1, 1), (2, 1, 2, 1, 2), (3, 1, 3, 1, 1), (4, 2, 1, 1, 2), (5, 2, 2, 2, 1), (6, 3, 3, 2, 4)]),
  :testday => ((:id, :driver, :race, :laps), [(1, 1, 1, 10), (2, 1, N, 20), (3, 2, 2, 10), (4, N, 3, 30), (5, 3, N, 10)]),
  :mentoring => ((:id, :pupil, :mentor, :season), [(1, 1, 2, 1988), (2, 1, 3, 1990), (3, 2, 3, 1988), (4, 3, 1, 1991)]),
  :license => ((:id, :driver, :points), [(1, 1, 10), (2, 3, 20)]))
const TYPES = Dict(:id => "BIGINT PRIMARY KEY", :name => "VARCHAR(40)", :surname => "VARCHAR(40)")
_lit(x) = x === N ? "NULL" : x isa Integer ? string(x) : "'$(x)'"
const ORDER = (:circuit, :team, :race, :driver, :result, :testday, :mentoring, :license)
const DDL = [["CREATE TABLE pormg_os_$(t) (" * join(["$(c) $(get(TYPES, c, "BIGINT"))" for c in ROWS[t][1]], ", ") * ")" for t in ORDER]; ]
const FILL = ["INSERT INTO pormg_os_$(t) VALUES " * join(["(" * join(_lit.(r), ", ") * ")" for r in ROWS[t][2]], ", ") for t in ORDER]
const EMPTY = ["DELETE FROM $(t)" for t in TABLES]
const DATA = Dict(t => [Dict{Symbol,Any}(zip(cols, r)) for r in rows] for (t, (cols, rows)) in ROWS)

# ── the relations: name on a table => the joins it takes, each (key of the row left, table reached, key of the row reached, nullable) ──
const HOPS = Dict(
  :driver => Dict(
    "results" => [(:id, :result, :driver, false)], "races" => [(:id, :result, :driver, nothing), (:race, :race, :id, nothing)],
    "teams" => [(:id, :result, :driver, nothing), (:team, :team, :id, nothing)],
    "testdays" => [(:id, :testday, :driver, true)], "tests" => [(:id, :testday, :driver, nothing), (:race, :race, :id, nothing)],
    "lessons" => [(:id, :mentoring, :pupil, false)], "mentors" => [(:id, :mentoring, :pupil, nothing), (:mentor, :driver, :id, nothing)],
    "license" => [(:id, :license, :driver, false)], "teachings" => [(:id, :mentoring, :mentor, false)], "pupils" => [(:id, :mentoring, :mentor, nothing), (:pupil, :driver, :id, nothing)]),
  :race => Dict(
    "circuit" => [(:circuit, :circuit, :id, false)], "results" => [(:id, :result, :race, false)],
    "drivers" => [(:id, :result, :race, nothing), (:driver, :driver, :id, nothing)],
    "testdays" => [(:id, :testday, :race, true)], "testers" => [(:id, :testday, :race, nothing), (:driver, :driver, :id, nothing)]),
  :result => Dict("driver" => [(:driver, :driver, :id, false)], "race" => [(:race, :race, :id, false)], "team" => [(:team, :team, :id, false)]),
  :testday => Dict("driver" => [(:driver, :driver, :id, true)], "race" => [(:race, :race, :id, true)]),
  :mentoring => Dict("pupil" => [(:pupil, :driver, :id, false)], "mentor" => [(:mentor, :driver, :id, false)]),
  :license => Dict("driver" => [(:driver, :driver, :id, false)]),
  :team => Dict("results" => [(:id, :result, :team, false)], "racers" => [(:id, :result, :team, nothing), (:driver, :driver, :id, nothing)]),
  :circuit => Dict("races" => [(:id, :race, :circuit, false)]))

mutable struct Join
  parent::Int             # 0 is the base row
  from::Symbol            # the key of the parent row
  table::Symbol
  to::Symbol
  inner::Bool             # a path that reaches it asks for INNER
  stated::Union{Nothing,String}
  on::Vector{Tuple{Symbol,Any}}
  outer::Bool             # a filter that must see a parent with no row here crosses it: an OR, or `@isnull => true` (#1367)
  reverse::Bool           # one of its paths is a reverse key or a ManyToMany, the joins such a filter makes LEFT
end
# What a segment is: a relation above, or the `cjoin` link `id` of the query's own table.
_hops(table, s, link) = link !== nothing && s == "id" && haskey(LINKS, (table, link.to)) ?
  [(:id, link.to, LINKS[(table, link.to)], link.null)] : HOPS[table][s]
const LINKS = Dict((:driver, :result) => :driver, (:race, :result) => :race, (:team, :result) => :team, (:driver, :license) => :driver)

# The joins of one relation path, added to `joins`; the number of the last one. `lefts` says whether the path is LEFT so far.
function _walk!(joins, base, path; stated = Dict{String,String}(), outer = false, link = nothing, first_decides = false)
  at, table, left = 0, base, false
  segments = isempty(path) ? String[] : String.(split(path, "__"))
  for (i, s) in enumerate(segments)
    own = i == 1 ? link : nothing
    hop = _hops(table, s, own)
    linked = own !== nothing && s == "id"
    for (from, reached, to, nullable) in hop
      left = left || nullable === true
      j = findfirst(x -> x.parent == at && x.from == from && x.table == reached && x.to == to, joins)
      if j === nothing
        push!(joins, Join(at, from, reached, to, !left, nothing, Tuple{Symbol,Any}[], false, false))
        j = length(joins)
      else
        first_decides || (joins[j].inner |= !left)
      end
      joins[j].outer |= outer
      joins[j].reverse |= nullable === nothing || (from === :id && !linked)
      at, table = j, reached
    end
    say = get(stated, join(segments[1:i], "__"), nothing)
    say === nothing || (left = say == "LEFT")
  end
  return at, table
end

"""
The rows of a query, `also` being paths that something else in it reaches: `values` is paths, `filters` is `(path, value, kind)`
with the kinds `:eq`, `:isnull` and `:or` (`Qor(path => value, "id" => 2)`), `ons` is `(path, [column => value], join type or nothing)`. A join that
several paths reach is one join; every condition declared for it narrows it; a stated type is its type, and a stated `LEFT` is
the type of the joins after it; otherwise it is INNER when any path that reaches it asks for INNER. `link` is a `cjoin` link,
`(; to, null, how, on)`. `:conflict` when two paths state different types for one join, which PormG refuses.
"""
function answer(base::Symbol, values, filters, ons; also = String[], link = nothing, first_decides = false)
  joins = Join[]
  if link !== nothing
    i = findfirst(o -> o[1] == "id", ons)   # an `on("id", …)` on the link: its type is the last word, and both conditions hold
    own = i === nothing ? ("id", link.on, link.how) : ("id", [link.on; ons[i][2]], something(ons[i][3], Some(link.how)))
    ons = [[o for o in ons if o[1] != "id"]; [own]]
  end
  stated = Dict{String,String}(p => t for (p, _, t) in ons if t !== nothing)
  col(path) = (i = findlast("__", path); i === nothing ? ("", Symbol(path)) : (path[1:first(i)-1], Symbol(path[last(i)+1:end])))
  reach(path) = ((rel, c) = col(path); (_walk!(joins, base, rel; stated = stated, link = link, first_decides)[1], c))
  outs = [reach(v) for v in values]
  wheres = [((rel, c) = col(k); (_walk!(joins, base, rel; stated = stated, outer = how !== :eq, link = link, first_decides)[1], c, v, how)) for (k, v, how) in filters]
  foreach(reach, also)
  for (p, conditions, t) in ons
    j, _ = _walk!(joins, base, p; stated = stated, link = link)
    append!(joins[j].on, conditions)
    t === nothing && continue
    joins[j].stated === nothing || joins[j].stated == t || return :conflict
    joins[j].stated = t
  end
  kind, promoted = String[], Bool[]
  for j in joins   # a parent comes before its children
    under = j.parent > 0 && _under_stated_left(joins, j.parent)
    push!(promoted, j.stated === nothing && ((j.outer && j.reverse) || (j.parent > 0 && promoted[j.parent])))
    push!(kind, j.stated !== nothing ? j.stated : under || promoted[end] || !j.inner ? "LEFT" : "INNER")
  end
  rows = [Any[r] for r in DATA[base]]
  for (n, j) in enumerate(joins)
    next = Vector{Any}[]
    for row in rows
      left = row[j.parent+1]
      key = left === nothing ? nothing : left[j.from]
      hits = key === nothing ? [] : [r for r in DATA[j.table] if r[j.to] !== nothing && r[j.to] == key && all(((c, v),) -> r[c] !== nothing && r[c] == v, j.on)]
      isempty(hits) && kind[n] == "LEFT" && push!(next, [row; nothing])
      append!(next, [[row; h] for h in hits])
    end
    rows = next
  end
  cell(row, at, c) = row[at+1] === nothing ? nothing : row[at+1][c]
  holds(row, (at, c, v, how)) = how === :isnull ? cell(row, at, c) === nothing : (cell(row, at, c) !== nothing && cell(row, at, c) == v) || (how === :or && row[1][:id] == 2)
  kept = [row for row in rows if all(w -> holds(row, w), wheres)]
  return sort!([Tuple(cell(row, at, c) for (at, c) in outs) for row in kept]; by = repr)
end
function _under_stated_left(joins, i)
  while i > 0
    joins[i].stated === nothing || return joins[i].stated == "LEFT"
    i = joins[i].parent
  end
  return false
end

# ── random queries ────────────────────────────────────────────────────────────────────────────────
const COLUMNS = Dict(:driver => [("surname", "Senna"), ("id", 2)], :race => [("name", "Japan"), ("year", 1991)], :result => [("position", 1), ("id", 2)],
  :testday => [("laps", 10), ("id", 3)], :mentoring => [("season", 1988), ("id", 2)], :team => [("name", "McLaren"), ("id", 2)],
  :circuit => [("name", "Suzuka"), ("id", 1)], :license => [("points", 10), ("id", 2)])
_is_link(table, s) = HOPS[table][s][1][4] === nothing   # a ManyToManyField, whose own path takes no `on(…)`
function _path(rng, table, depth; plain = false, link = nothing)
  rel = String[]
  if link !== nothing && depth > 0 && rand(rng) < 0.4
    push!(rel, "id")
    table, depth = link.to, depth - 1
  end
  for _ in 1:depth
    names = sort!([s for s in keys(HOPS[table]) if !(plain && _is_link(table, s))])
    s = rand(rng, names)
    push!(rel, s)
    table = HOPS[table][s][end][2]
  end
  return join(rel, "__"), table
end
_join(rel, c) = isempty(rel) ? c : string(rel, "__", c)

"""
One random query: what `answer` takes, and how each column is written. The `on(…)` paths are drawn first and the columns
mostly from the relations that share their joins, so most queries have a shared one. With `on = false` the query has no
`on(…)` and no `cjoin`, and its paths are longer and more often the two that share a nullable key (`testdays`, `tests`).
"""
function random_query(rng; on = true)
  on || return _random_plain(rng)
  base = rand(rng, (:driver, :driver, :driver, :race, :team))
  link = nothing
  if rand(rng) < 0.35
    to = base === :driver ? rand(rng, (:result, :result, :license)) : :result
    c, v = rand(rng, COLUMNS[to])
    link = (; to, null = rand(rng, Bool), how = rand(rng, (nothing, nothing, "INNER", "LEFT")), on = rand(rng, Bool) ? Tuple{Symbol,Any}[] : Tuple{Symbol,Any}[(Symbol(c), v)])
  end
  ons = Any[]
  for _ in 1:(link === nothing ? rand(rng, (1, 1, 2)) : rand(rng, 0:1))
    rel, table = _path(rng, base, rand(rng, (1, 1, 2, 3)); plain = true, link)
    any(o -> o[1] == rel, ons) && continue
    c, v = rand(rng, COLUMNS[table])
    kind = rand(rng, (nothing, nothing, "INNER", "LEFT"))
    push!(ons, (rel, kind !== nothing && rand(rng) < 0.3 ? Tuple{Symbol,Any}[] : Tuple{Symbol,Any}[(Symbol(c), v)], kind))
  end
  column() = (r = _path(rng, base, rand(rng, (0, 1, 1, 1, 2, 2, 3)); link); (_join(r[1], first(rand(rng, COLUMNS[r[2]]))), r[1]))
  values = unique!([column()[1] for _ in 1:rand(rng, 1:3)])
  filters = Any[]
  for _ in 1:rand(rng, (0, 0, 0, 1, 1, 2))
    rel, table = _path(rng, base, rand(rng, (0, 1, 1, 2)); link)
    c, v = rand(rng, COLUMNS[table])
    push!(filters, (_join(rel, c), v, rand(rng, (:eq, :eq, :isnull, :or))))
  end
  extra = rand(rng) < 0.35 ? (rand(rng, (:order, :window, :outer_ref)), column()[1]) : nothing
  return (; base, values, filters, ons, link, extra, styles = [rand(rng, (:plain, :plain, :coalesce, :case)) for _ in values])
end
function _random_plain(rng)
  base = rand(rng, (:driver, :driver, :driver, :race))
  pair = base === :driver ? ("testdays", "tests") : ("testdays", "testers")
  function column(rel = rand(rng) < 0.7 ? rand(rng, pair) : nothing)
    if rel !== nothing   # one of the two paths over the nullable link table, and up to two hops more
      table = HOPS[base][rel][end][2]
      more, table = _path(rng, table, rand(rng, (0, 0, 1, 1, 2)))
      isempty(more) || (rel = string(rel, "__", more))
    else
      rel, table = _path(rng, base, rand(rng, (0, 1, 2)))
    end
    return _join(rel, first(rand(rng, COLUMNS[table]))), table
  end
  values = unique!(rand(rng) < 0.7 ? [column(pair[1])[1], column(pair[2])[1]] : [column()[1] for _ in 1:rand(rng, 1:3)])
  filters = Any[]
  for _ in 1:rand(rng, (0, 0, 0, 1, 2))
    path, table = column()
    c = String(last(split(path, "__")))
    push!(filters, (path, only(v for (k, v) in COLUMNS[table] if k == c), rand(rng, (:eq, :eq, :isnull, :or))))
  end
  extra = rand(rng) < 0.25 ? (rand(rng, (:order, :window, :outer_ref)), column()[1]) : nothing
  return (; base, values, filters, ons = Any[], link = nothing, extra, styles = [rand(rng, (:plain, :plain, :coalesce, :case)) for _ in values])
end
_model(m, base) = getproperty(m, Symbol(uppercasefirst(String(base))))
# The query's own table, with its `cjoin` link and its `on(…)` paths.
function declared(m, q)
  h = _model(m, q.base).objects
  if q.link !== nothing
    l = q.link
    field = Models.ForeignKey(_model(m, l.to), pk_field = String(LINKS[(q.base, l.to)]), null = l.null, how = l.how)
    h = h.cjoin("id" => uppercasefirst(String(l.to)); field, filters = Any[String(c) => v for (c, v) in l.on], warn = false)
  end
  for (p, conditions, t) in q.ons
    args = [String(c) => v for (c, v) in conditions]
    h = t === nothing ? h.on(p, args...) : h.on(p, args...; join_type = t)
  end
  return h
end
# The query with its columns in the order `perm`; its rows, each back in the order of `q.values`.
function build(m, q, perm = eachindex(q.values))
  h = declared(m, q)
  written(i) = (p = q.values[i]; q.styles[i] === :plain ? "c$(i)" => p : q.styles[i] === :coalesce ? "c$(i)" => Coalesce(F(p), F(p)) :
                "c$(i)" => Case(When("id__@gt" => 0, then = F(p)), default = F(p)))
  columns = Any[written(i) for i in perm]
  if q.extra !== nothing
    kind, p = q.extra
    kind === :window && pushfirst!(columns, "x" => RowNumber(over = WindowOver(partition_by = [p], order_by = ["id"])))
    kind === :outer_ref && pushfirst!(columns, "x" => Case(When(Q(Exists(m.Circuit.objects.filter("id" => OuterRef(p)))), then = 1), default = 0))
    kind === :order && (h = h.order_by(p))
  end
  h = h.values(columns...)
  return filtered(h, q)
end
filtered(h, q) = foldl((h, (p, v, how)) -> h.filter(how === :eq ? p => v : how === :isnull ? "$(p)__@isnull" => true : Qor(p => v, "id" => 2)), q.filters; init = h)
rows_of(q, list) = sort!([Tuple(_plain(r[Symbol("c$(i)")]) for i in eachindex(q.values)) for r in list]; by = repr)
_plain(x) = x === missing ? nothing : x isa Integer ? Int(x) : x isa AbstractString ? String(x) : x
expected(q) = answer(q.base, q.values, q.filters, q.ons; q.link, also = q.extra === nothing ? String[] : [q.extra[2]])
# Does the answer change when the path that comes first decides a shared join's type, as it did for a query with no `on(…)`?
# One whose answer does not cannot show that fault.
depends_on_the_rule(q) = any(perm -> answer(q.base, q.values[perm], q.filters, q.ons; q.link, first_decides = true) !=
  answer(q.base, q.values[perm], q.filters, q.ons; q.link), (eachindex(q.values), reverse(eachindex(q.values))))
# Does the answer depend on an `on(…)` or `cjoin` condition? A query whose answer does not cannot show one being lost.
function depends_on_conditions(q)
  bare = Any[(p, Tuple{Symbol,Any}[], t) for (p, _, t) in q.ons]
  link = q.link === nothing ? nothing : merge(q.link, (; on = Tuple{Symbol,Any}[]))
  return expected(q) != expected(merge(q, (; ons = bare, link)))
end
end
