# `crossed_names`: models whose fields and columns trade names, a key with a number, a date with a text (#2080).
#
# A row is keyed by the field's name in every read, whatever its column is called. So each reader must give the row's own values,
# and `save()`, `delete()`, `add()` and `remove()` on a fetched row must write that row. The answers are worked out on tables keyed
# by the fields, and the database is filled and read back with plain SQL, by column.
#
# A query is `(op, table, id, reader, sets, other)`: the row `id` of `table`, got by `reader`, then `op` on it.
using DataFrames, JSON
const CROSSED = (
  team = [(:id, "founded", :int), (:founded, "id", :int), (:name, "name", :text)],
  race = [(:id, "year", :int), (:year, "id", :int), (:name, "day", :text), (:day, "name", :date)],
  driver = [(:id, "number", :int), (:number, "id", :int), (:surname, "born", :text), (:born, "surname", :date), (:active, "active", :bool),
            (:team, "mentor", :int), (:mentor, "team", :int)],
  result = [(:id, "id", :int), (:driver, "points", :int), (:points, "driver", :int)],
  entry = [(:id, "id", :int), (:driver, "race", :int), (:race, "driver", :int)])
const CROSSED_ORDER = (:team, :race, :driver, :result, :entry)
const CROSSED_READERS = (:get, :first, :last, :list, :star, :found, :related, :linked, :prefetched, :prefetched_links)

struct CrossedTarget; m::Module; pool::Any; end
crossed_table(table) = "pormg_qo_x_$table"
crossed_sql(t::CrossedTarget, sql) = PormG.ConnectionPool.fetch(t.pool, sql)
function define_crossed(mod::Symbol)
  @eval Main module $mod
  import PormG.Models
  Team = Models.Model("pormg_qo_x_team", id = Models.IDField(generated = false, db_column = "founded"), founded = Models.BigIntegerField(unique = true, db_column = "id"), name = Models.CharField(max_length = 40))
  Race = Models.Model("pormg_qo_x_race", id = Models.IDField(generated = false, db_column = "year"), year = Models.BigIntegerField(unique = true, db_column = "id"),
    name = Models.CharField(max_length = 40, db_column = "day"), day = Models.DateField(null = true, db_column = "name"))
  Driver = Models.Model("pormg_qo_x_driver", id = Models.IDField(generated = false, db_column = "number"), number = Models.BigIntegerField(unique = true, db_column = "id"),
    surname = Models.CharField(max_length = 40, db_column = "born"), born = Models.DateField(null = true, db_column = "surname"), active = Models.BooleanField(null = true),
    team = Models.ForeignKey(Team, related_name = "drivers", null = true, on_delete = "SET_NULL", db_column = "mentor"),
    mentor = Models.ForeignKey("Driver", related_name = "students", null = true, on_delete = "SET_NULL", db_column = "team"),
    races = Models.ManyToManyField("Race", through = "Entry", source_field = "driver", target_field = "race", related_name = "drivers"))
  Result = Models.Model("pormg_qo_x_result", id = Models.IDField(generated = false), driver = Models.ForeignKey(Driver, related_name = "results", on_delete = "CASCADE", db_column = "points"),
    points = Models.IntegerField(db_column = "driver"))
  Entry = Models.Model("pormg_qo_x_entry", id = Models.IDField(), driver = Models.ForeignKey(Driver, related_name = "+", on_delete = "CASCADE", db_column = "race"),
    race = Models.ForeignKey(Race, related_name = "+", on_delete = "CASCADE", db_column = "driver"))
  Models.@models Team Race Driver Result Entry
  end
end
crossed_target(mod::Symbol, key::String) = (define_crossed(mod); Base.invokelatest(_crossed_target, Base.invokelatest(getproperty, Main, mod), key))
function _crossed_target(m::Module, key::String)
  PormG.Models.set_models(m; key)
  t = CrossedTarget(m, PormG.config[key].connections)
  drop_crossed(t)
  for table in CROSSED_ORDER; PormG.Migrations.ensure_table!(model(m, table), key; force = true); end
  return t
end
drop_crossed(t::CrossedTarget) = for table in reverse(CROSSED_ORDER); crossed_sql(t, "DROP TABLE IF EXISTS $(crossed_table(table))"); end

# Each row's number, year and founding year is another row's key, so a value read under the wrong name always names a row.
function crossed_tables(rng)
  tables = Tables()
  turned(n) = (k = rand(rng, 1:max(n - 1, 1)); [mod1(i + k, n) for i in 1:n])
  n = rand(rng, 2:3); tables[:team] = [Row(:id => i, :founded => turned, :name => rand(rng, WORDS)) for (i, turned) in enumerate(turned(n))]
  m = rand(rng, 2:4); tables[:race] = [Row(:id => i, :year => y, :name => rand(rng, WORDS), :day => rand(rng, [DAYS; N])) for (i, y) in enumerate(turned(m))]
  d = rand(rng, 3:5)
  tables[:driver] = [Row(:id => i, :number => x, :surname => rand(rng, WORDS), :born => rand(rng, [DAYS; N]), :active => rand(rng, (true, false, N)), :team => rand(rng, [1:n; N]),
    :mentor => rand(rng, [1:i-1; N])) for (i, x) in enumerate(turned(d))]
  tables[:result] = [Row(:id => i, :driver => rand(rng, 1:d), :points => rand(rng, 1:d)) for i in 1:rand(rng, 0:5)]
  pairs = unique([(rand(rng, 1:d), rand(rng, 1:m)) for _ in 1:rand(rng, 0:6)])
  tables[:entry] = [Row(:id => i, :driver => a, :race => b) for (i, (a, b)) in enumerate(pairs)]
  return tables
end
function fill_crossed(t::CrossedTarget, tables::Tables)
  crossed_sql(t, "UPDATE $(crossed_table(:driver)) SET team = NULL")          # the mentor's key, which MySQL checks row by row
  for table in reverse(CROSSED_ORDER); crossed_sql(t, "DELETE FROM $(crossed_table(table))"); end
  for table in CROSSED_ORDER
    isempty(tables[table]) && continue
    fields = [f for f in CROSSED[table] if table !== :entry || f[1] !== :id]     # a link is numbered by the database, which then goes on from there
    rows = join(["(" * join([_sql(r[f[1]]) for f in fields], ", ") * ")" for r in tables[table]], ", ")
    crossed_sql(t, "INSERT INTO $(crossed_table(table)) ($(join([f[2] for f in fields], ", "))) VALUES $rows")
  end
end
_crossed_value(type, x) = x === missing || x === nothing ? N : type === :bool ? x != 0 : type === :date ? Date(first(string(x), 10)) : type === :int ? Int(x) : String(x)
# What a table holds, whatever the rows' order. A link's own key is the database's.
function crossed_stored(t::CrossedTarget)
  held = Dict{Symbol,Set{Any}}()
  for table in CROSSED_ORDER
    fields = [f for f in CROSSED[table] if table !== :entry || f[1] !== :id]
    frame = DataFrame(crossed_sql(t, "SELECT $(join(["$(f[2]) AS c$i" for (i, f) in enumerate(fields)], ", ")) FROM $(crossed_table(table))"))
    held[table] = Set{Any}(Tuple(_crossed_value(f[3], r[i]) for (i, f) in enumerate(fields)) for r in eachrow(frame))
  end
  return held
end
crossed_form(tables) = Dict{Symbol,Set{Any}}(k => Set{Any}(Tuple(r[f[1]] for f in CROSSED[k] if k !== :entry || f[1] !== :id) for r in tables[k]) for k in CROSSED_ORDER)
crossed_row(table, r) = Row(f[1] => r[f[1]] for f in CROSSED[table])
crossed_got(table, get) = Row(f[1] => plain(get(f[1])) for f in CROSSED[table])

# The fetched row, or `nothing` where the reader has no way to it.
function crossed_fetch(t::CrossedTarget, q, tables)
  M, rows = model(t.m, q.table), tables[q.table]
  want = rows[findfirst(r -> r[:id] == q.id, rows)]
  one(h) = (found = [r for r in h.all().list() if r.pk == q.id]; isempty(found) ? "no row with the key $(q.id)" : found[1])
  h = M.objects.filter("id" => q.id)
  q.reader === :get && return M.objects.get("id" => q.id)
  q.reader === :first && return h.first()
  q.reader === :last && return h.order_by("id").last()
  q.reader === :list && return h.list()[1]
  q.reader === :star && return h.values("*").list()[1]
  unique_field = (team = "founded", race = "year", driver = "number", result = "")[q.table]
  q.reader === :found && return isempty(unique_field) ? nothing : M.objects.get_or_create(unique_field => want[Symbol(unique_field)], defaults = ["name" => "x"][1:0])[1]
  if q.table === :driver && q.reader in (:related, :prefetched)
    want[:team] === N && return nothing
    teams = q.reader === :related ? t.m.Team.objects : t.m.Team.objects.prefetch_related("drivers")
    return one(teams.filter("id" => want[:team]).first().drivers)
  elseif q.table === :result && q.reader in (:related, :prefetched)
    drivers = q.reader === :related ? t.m.Driver.objects : t.m.Driver.objects.prefetch_related("results")
    return one(drivers.filter("id" => want[:driver]).first().results)
  elseif q.table in (:driver, :race) && q.reader in (:linked, :prefetched_links)
    far, accessor = q.table === :driver ? (:race, :drivers) : (:driver, :races)
    links = [e for e in tables[:entry] if e[q.table] == q.id]
    isempty(links) && return nothing
    h = model(t.m, far).objects
    q.reader === :linked || (h = h.prefetch_related(String(accessor)))
    return one(getproperty(h.filter("id" => links[1][far]).first(), accessor))
  end
  return nothing
end

function check_crossed(t::CrossedTarget, q, tables::Tables)
  none = Tuple{String,Any,Any}[]
  q.op === :read && return check_crossed_read(t, q, tables)
  row = attempt(() -> crossed_fetch(t, q, tables))
  row === nothing && return (none, false, "no row to read that way")
  (row isa Refused || row isa Broken) && return ([("$(q.reader)", row.why, "the row")], false, "")
  row isa String && return ([("$(q.reader)", row, "the row")], false, "")
  want_row = crossed_row(q.table, tables[q.table][findfirst(r -> r[:id] == q.id, tables[q.table])])
  got = attempt(() -> crossed_got(q.table, k -> row[k]))
  got == want_row || return ([("the row of $(q.reader)", got isa Broken || got isa Refused ? got.why : got, want_row)], false, "")
  want, id = copied(tables), q.id
  if q.op === :save
    r = want[q.table][findfirst(r -> r[:id] == id, want[q.table])]
    for (k, v) in q.sets; r[k] = v; end
  elseif q.op === :delete
    filter!(r -> r[:id] != id, want[q.table])
    gone(table, field) = filter!(r -> r[field] != id, want[table])
    unset(field) = foreach(r -> r[field] == id && (r[field] = N), want[:driver])
    q.table === :team ? unset(:team) : q.table === :race ? gone(:entry, :race) : q.table === :driver && (gone(:result, :driver); gone(:entry, :driver); unset(:mentor))
  else
    filter!(e -> !(e[q.table] == id && e[q.table === :driver ? :race : :driver] == q.other), want[:entry])
    q.op === :add && push!(want[:entry], q.table === :driver ? Row(:id => 0, :driver => id, :race => q.other) : Row(:id => 0, :race => id, :driver => q.other))
  end
  done = attempt() do
    if q.op === :save
      for (k, v) in q.sets; setproperty!(row, k, v === N ? missing : v); end
      row.save()
    elseif q.op === :delete
      row.delete()
    else
      far, accessor = q.table === :driver ? (:race, :races) : (:driver, :drivers)
      getproperty(getproperty(row, accessor), q.op)(model(t.m, far).objects.get("id" => q.other))     # the target is a fetched row too
    end
    true
  end
  after = crossed_stored(t)
  if done isa Broken || done isa Refused
    return ([("$(q.op) after $(q.reader)", done.why, "a write")], false, "")
  end
  after == crossed_form(want) || return ([("$(q.op) after $(q.reader)", after, crossed_form(want))], false, "")
  return (none, true, "")
end

# Every way to read a whole table, each against the rows.
function check_crossed_read(t::CrossedTarget, q, tables)
  M, fields = model(t.m, q.table), CROSSED[q.table]
  want = [crossed_row(q.table, r) for r in sort(tables[q.table]; by = r -> r[:id])]
  h() = M.objects.order_by("id")
  T = NamedTuple{Tuple(f[1] for f in fields),Tuple{(f[3] === :int ? Union{Missing,Int} : f[3] === :bool ? Union{Missing,Bool} : f[3] === :date ? Union{Missing,Date} : Union{Missing,String} for f in fields)...}}
  reads = (
    list = () -> [crossed_got(q.table, k -> r[k]) for r in h().list()],
    star = () -> [crossed_got(q.table, k -> r[k]) for r in h().values("*", "again" => "id").list()],
    dict = () -> [crossed_got(q.table, k -> r[k]) for r in h().list(:dict)],
    json = () -> [Row(f[1] => _crossed_value(f[3], r[String(f[1])]) for f in fields) for r in JSON.parse(h().list(:json))],
    frame = () -> (df = DataFrame(h()); [crossed_got(q.table, k -> r[k]) for r in eachrow(df)]),
    typed = () -> [crossed_got(q.table, k -> getproperty(r, k)) for r in h().list(T)],
    distinct = () -> [crossed_got(q.table, k -> r[k]) for r in h().distinct().list()],
    count = () -> M.objects.distinct().count() == length(want) && M.objects.distinct().offset(length(want)).exists() == false ? want : "count() and exists() of distinct rows")
  found = Tuple{String,Any,Any}[]
  for (name, read) in pairs(reads)
    got = attempt(read)
    got == want || push!(found, ("$name of $(q.table)", got isa Broken || got isa Refused ? got.why : got, want))
  end
  return (found, isempty(found), "")
end

function random_crossed(rng, tables::Tables)
  table = rand(rng, (:driver, :driver, :driver, :race, :team, :result))
  op = rand(rng, (:read, :save, :save, :delete, :delete, :add, :remove))
  op in (:add, :remove) && (table = rand(rng, (:driver, :race)))
  isempty(tables[table]) && (table = :driver)
  values = Dict(:name => WORDS, :surname => WORDS, :day => (DAYS..., N), :born => (DAYS..., N), :active => (true, false, N), :points => (1, 2, 3, 77), :team => (1, 2, N), :mentor => (1, N))
  settable = [f[1] for f in CROSSED[table] if haskey(values, f[1])]
  sets = op === :save ? [k => rand(rng, values[k]) for k in shuffle(rng, settable)[1:rand(rng, 1:min(2, end))]] : Pair{Symbol,Any}[]
  other = op in (:add, :remove) ? rand(rng, tables[table === :driver ? :race : :driver])[:id] : 0
  return (; op, table, id = rand(rng, tables[table])[:id], reader = rand(rng, CROSSED_READERS), sets, other)
end

FAMILIES[:crossed_names] = (; target = crossed_target, tables = crossed_tables, fill = fill_crossed, random = random_crossed, check = check_crossed, refill = true, drop = drop_crossed, sample = 30)
