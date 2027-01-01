# `key_types`: keys to a text, a date and a UUID column, a primary key that is text, and a key to a key (#2081).
#
# The codes are texts that one number writes ("7", "007", "07") and texts that differ in case, so a key that is read, bound or
# stored as a number, or compared without its case, reaches another row. The answers are worked out in Julia, and the database is
# filled and read back with plain SQL.
#
# A query is `(op, table, where, sets, rows, key, other, reader)`; what each operation uses is said where it is worked out.
using DataFrames
const KEYED = (
  team = [(:code, :text), (:name, :text)],
  race = [(:id, :int), (:day, :date), (:name, :text)],
  driver = [(:id, :int), (:code, :text), (:licence, :uuid), (:surname, :text)],
  profile = [(:driver, :text), (:bio, :text)],
  result = [(:id, :int), (:points, :int), (:driver, :text), (:team, :text), (:race, :date), (:licence, :uuid)],
  note = [(:id, :int), (:profile, :text), (:body, :text)],
  entry = [(:id, :int), (:driver, :text), (:team, :text)])
const KEYED_ORDER = (:team, :race, :driver, :profile, :result, :note, :entry)
const CODES = ("7", "007", "07", "70", "a", "A", "7a")
const UUIDS_ = ["550e8400-e29b-41d4-a716-44665544000$i" for i in 0:5]
const KEYED_DAYS = [Date(1988, 5, 15), Date(1988, 5, 16), Date(1990, 10, 21), Date(2007, 1, 7)]
const DEFAULT_TEAM = "WIL"                     # where SET_DEFAULT sends a result; never deleted

struct KeyedTarget; m::Module; pool::Any; end
keyed_table(table) = "pormg_qo_k_$table"
keyed_sql(t::KeyedTarget, sql) = PormG.ConnectionPool.fetch(t.pool, sql)
function define_keyed(mod::Symbol)
  @eval Main module $mod
  import PormG.Models
  Team = Models.Model("pormg_qo_k_team", code = Models.CharField(max_length = 3, primary_key = true), name = Models.CharField(max_length = 40))
  Race = Models.Model("pormg_qo_k_race", id = Models.IDField(generated = false), day = Models.DateField(unique = true), name = Models.CharField(max_length = 40))
  Driver = Models.Model("pormg_qo_k_driver", id = Models.IDField(generated = false), code = Models.CharField(max_length = 3, unique = true), licence = Models.UUIDField(unique = true, null = true),
    surname = Models.CharField(max_length = 40), teams = Models.ManyToManyField("Team", through = "Entry", source_field = "driver", target_field = "team", related_name = "drivers"))
  Profile = Models.Model("pormg_qo_k_profile", driver = Models.OneToOneField(Driver, pk_field = "code", primary_key = true, related_name = "profile", on_delete = "CASCADE"), bio = Models.CharField(max_length = 40))
  Result = Models.Model("pormg_qo_k_result", id = Models.IDField(generated = false), points = Models.IntegerField(), driver = Models.ForeignKey(Driver, pk_field = "code", related_name = "results", on_delete = "CASCADE"),
    team = Models.ForeignKey(Team, related_name = "results", null = true, default = "WIL", on_delete = "SET_DEFAULT"),
    race = Models.ForeignKey(Race, pk_field = "day", related_name = "results", null = true, on_delete = "SET_NULL"),
    licence = Models.ForeignKey(Driver, pk_field = "licence", related_name = "licensed", null = true, on_delete = "SET_NULL"))
  Note = Models.Model("pormg_qo_k_note", id = Models.IDField(generated = false), profile = Models.ForeignKey(Profile, related_name = "notes", on_delete = "CASCADE"), body = Models.CharField(max_length = 40))
  Entry = Models.Model("pormg_qo_k_entry", id = Models.IDField(), driver = Models.ForeignKey(Driver, pk_field = "code", related_name = "+", on_delete = "CASCADE"), team = Models.ForeignKey(Team, related_name = "+", on_delete = "CASCADE"))
  Models.@models Team Race Driver Profile Result Note Entry
  end
end
keyed_target(mod::Symbol, key::String) = (define_keyed(mod); Base.invokelatest(_keyed_target, Base.invokelatest(getproperty, Main, mod), key))
function _keyed_target(m::Module, key::String)
  PormG.Models.set_models(m; key)
  t = KeyedTarget(m, PormG.config[key].connections)
  drop_keyed(t)
  for table in KEYED_ORDER; PormG.Migrations.ensure_table!(model(m, table), key; force = true); end
  return t
end
drop_keyed(t::KeyedTarget) = for table in reverse(KEYED_ORDER); keyed_sql(t, "DROP TABLE IF EXISTS $(keyed_table(table))"); end

function keyed_tables(rng)
  tables = Tables()
  some(values, n) = shuffle(rng, collect(values))[1:n]
  teams = [some(CODES, rand(rng, 2:4)); DEFAULT_TEAM]
  tables[:team] = [Row(:code => c, :name => rand(rng, WORDS)) for c in teams]
  days = some(KEYED_DAYS, rand(rng, 2:4))
  tables[:race] = [Row(:id => i, :day => d, :name => rand(rng, WORDS)) for (i, d) in enumerate(days)]
  codes, licences = some(CODES, rand(rng, 2:5)), shuffle(rng, UUIDS_)
  tables[:driver] = [Row(:id => i, :code => c, :licence => rand(rng) < 0.7 ? licences[i] : N, :surname => rand(rng, WORDS)) for (i, c) in enumerate(codes)]
  held = [[r[:licence] for r in tables[:driver] if r[:licence] !== N]; N]
  tables[:profile] = [Row(:driver => c, :bio => rand(rng, WORDS)) for c in some(codes, rand(rng, 0:length(codes)))]
  tables[:result] = [Row(:id => i, :points => rand(rng, 0:3), :driver => rand(rng, codes), :team => rand(rng, [teams; N]), :race => rand(rng, [days; N]), :licence => rand(rng, held)) for i in 1:rand(rng, 1:6)]
  tables[:note] = isempty(tables[:profile]) ? Row[] : [Row(:id => i, :profile => rand(rng, tables[:profile])[:driver], :body => rand(rng, WORDS)) for i in 1:rand(rng, 0:3)]
  pairs = unique([(rand(rng, codes), rand(rng, teams)) for _ in 1:rand(rng, 0:5)])
  tables[:entry] = [Row(:id => i, :driver => a, :team => b) for (i, (a, b)) in enumerate(pairs)]
  return tables
end
function fill_keyed(t::KeyedTarget, tables::Tables)
  for table in reverse(KEYED_ORDER); keyed_sql(t, "DELETE FROM $(keyed_table(table))"); end
  for table in KEYED_ORDER
    isempty(tables[table]) && continue
    names = [c[1] for c in KEYED[table] if table !== :entry || c[1] !== :id]     # a link is numbered by the database, which then goes on from there
    rows = join(["(" * join([_sql(r[n]) for n in names], ", ") * ")" for r in tables[table]], ", ")
    keyed_sql(t, "INSERT INTO $(keyed_table(table)) ($(join(names, ", "))) VALUES $rows")
  end
end
_keyed_value(type, x) = x === missing || x === nothing ? N : type === :int ? Int(x) : type === :date ? Date(first(string(x), 10)) : type === :uuid ? lowercase(string(x)) : String(x)
_keyed_type(table, name) = KEYED[table][findfirst(c -> c[1] === name, KEYED[table])][2]
function keyed_stored(t::KeyedTarget)
  held = Dict{Symbol,Set{Any}}()
  for table in KEYED_ORDER
    columns = [c for c in KEYED[table] if table !== :entry || c[1] !== :id]
    frame = DataFrame(keyed_sql(t, "SELECT $(join(["$(c[1]) AS c$i" for (i, c) in enumerate(columns)], ", ")) FROM $(keyed_table(table))"))
    # A text key that SQLite holds as a number is a wrong answer, and not a number to read as text.
    held[table] = Set{Any}(Tuple(c[2] === :text && r[i] isa Number ? "the number $(r[i])" : _keyed_value(c[2], r[i]) for (i, c) in enumerate(columns)) for r in eachrow(frame))
  end
  return held
end
keyed_form(tables) = Dict{Symbol,Set{Any}}(k => Set{Any}(Tuple(r[c[1]] for c in KEYED[k] if k !== :entry || c[1] !== :id) for r in tables[k]) for k in KEYED_ORDER)

# A path of `result`, and the table and column it ends in through its key.
const KEYED_PATHS = Dict("driver" => N, "team" => N, "race" => N, "licence" => N, "points" => N, "driver__surname" => (:driver, :driver, :code, :surname), "driver__code" => (:driver, :driver, :code, :code),
  "driver__licence" => (:driver, :driver, :code, :licence), "team__name" => (:team, :team, :code, :name), "race__name" => (:race, :race, :day, :name), "race__day" => (:race, :race, :day, :day), "licence__code" => (:licence, :driver, :licence, :code))
_keyed_kind(path) = KEYED_PATHS[path] === N ? _keyed_type(:result, Symbol(path)) : _keyed_type(KEYED_PATHS[path][2], KEYED_PATHS[path][4])
function keyed_read(tables, row, path)
  hop = KEYED_PATHS[path]
  hop === N && return row[Symbol(path)]
  (key, table, to, column) = hop
  row[key] === N && return N
  i = findfirst(r -> r[to] == row[key], tables[table])
  return i === nothing ? N : tables[table][i][column]
end
keyed_holds(tables, row, where) = all(c -> compare(c[2], keyed_read(tables, row, c[1]), c[3]) === true, where)
function keyed_leaf(rng)
  path = rand(rng, (sort!(collect(keys(KEYED_PATHS)))..., "driver", "team", "race", "licence"))
  kind = _keyed_kind(path)
  pool = kind === :text ? (path in ("driver__surname", "team__name", "race__name") ? WORDS : (CODES..., DEFAULT_TEAM)) : kind === :date ? KEYED_DAYS : kind === :uuid ? UUIDS_ : 0:3
  op = rand(rng, (:eq, :eq, :ne, :in, :nin, :isnull, (kind === :date ? (:gt, :lte, :range) : kind === :text ? (:startswith,) : (:eq,))...))
  value = op === :isnull ? rand(rng, Bool) : op in (:in, :nin) ? [rand(rng, pool) for _ in 1:rand(rng, 1:3)] : op === :range ? sort!([rand(rng, pool) for _ in 1:2]) : op === :startswith ? rand(rng, ("7", "0", "a")) : rand(rng, pool)
  return (path, op, value)
end
keyed_filter(h, where) = (for (path, op, value) in where; h = h.filter(_key(path, op) => value); end; h)

# The rows a delete of `table`'s row with the key `key` leaves.
function keyed_delete!(want, table, key)
  drop(t, column, k) = filter!(r -> r[column] != k, want[t])
  set(column, k, v) = foreach(r -> r[column] == k && (r[column] = v), want[:result])
  profile(k) = (drop(:note, :profile, k); drop(:profile, :driver, k))
  if table === :driver
    licence = want[:driver][findfirst(r -> r[:code] == key, want[:driver])][:licence]
    profile(key); drop(:result, :driver, key); drop(:entry, :driver, key); drop(:driver, :code, key)
    licence === N || set(:licence, licence, N)
  elseif table === :team
    drop(:entry, :team, key); set(:team, key, DEFAULT_TEAM); drop(:team, :code, key)
  elseif table === :race
    set(:race, key, N); drop(:race, :day, key)
  else
    profile(key)
  end
end
const KEYED_NAMES = (driver = "code", team = "code", race = "day", profile = "driver")
_keyed_sent(v) = v === N ? missing : v

function check_keyed(t::KeyedTarget, q, tables::Tables)
  none, m = Tuple{String,Any,Any}[], t.m
  answer(name, got, want) = got == want ? (none, true, "") : ([(name, got isa Broken || got isa Refused ? got.why : got, want)], false, "")
  if q.op === :filter
    # The results a filter keeps, read with columns on both sides of their keys; then `count()`.
    paths = ["id", "driver", "team", "race", "licence", "driver__surname", "team__name", "race__name", "licence__code"]
    read(r, p) = p == "id" ? r[:id] : keyed_read(tables, r, p)
    kept = [r for r in tables[:result] if keyed_holds(tables, r, q.where)]
    want = sort([Any[read(r, p) for p in paths] for r in kept]; by = first)
    got = attempt(() -> sort([Any[_keyed_value(p == "id" ? :int : _keyed_kind(p), r[Symbol(p)]) for p in paths] for r in keyed_filter(m.Result.objects, q.where).values(paths...).list()]; by = first))
    got == want || return answer("filter", got, want)
    return answer("count", attempt(() -> keyed_filter(m.Result.objects, q.where).count()), length(kept))
  elseif q.op === :related
    # The rows that point at each row: counted by a join, by the accessor and by a prefetch.
    of(d) = sort([r[:id] for r in tables[:result] if r[:driver] == d[:code]])
    want = Dict(d[:code] => of(d) for d in tables[:driver])
    got = attempt(() -> Dict(String(r.code) => Int(r.n) for r in m.Driver.objects.values("code", "n" => Count("results__id")).list()))
    numbers = Dict(k => length(v) for (k, v) in want if !isempty(v))          # the join is INNER: a driver with no result has no row
    got == numbers || return answer("counted by a join", got, numbers)
    got = attempt(() -> Dict(String(d.code) => sort([Int(r.id) for r in d.results.all().list()]) for d in m.Driver.objects.list()))
    got == want || return answer("the accessor", got, want)
    got = attempt(() -> Dict(String(d.code) => sort([Int(r.id) for r in d.results.all().list()]) for d in m.Driver.objects.prefetch_related("results").list()))
    got == want || return answer("prefetch_related", got, want)
    links = Dict(d[:code] => sort([e[:team] for e in tables[:entry] if e[:driver] == d[:code]]) for d in tables[:driver])
    return answer("the many-to-many", attempt(() -> Dict(String(d.code) => sort([String(x.code) for x in d.teams.all().list()]) for d in m.Driver.objects.prefetch_related("teams").list())), links)
  end
  want = copied(tables)
  if q.op in (:create, :bulk_insert)
    append!(want[:result], copy.(q.rows))
  elseif q.op === :update
    for r in want[:result]; keyed_holds(tables, r, q.where) && foreach(((k, v),) -> r[k] = v, q.sets); end
  elseif q.op in (:save, :bulk_update)
    for r in want[:result]; r[:id] in q.other && foreach(((k, v),) -> r[k] = v, q.sets); end
  elseif q.op === :delete
    keyed_delete!(want, q.table, q.key)
  else
    filter!(e -> !(e[:driver] == q.key && e[:team] in q.other), want[:entry])
    q.op === :add && append!(want[:entry], [Row(:id => 0, :driver => q.key, :team => x) for x in q.other])
  end
  sent(r) = [String(k) => _keyed_sent(v) for (k, v) in r]
  done = attempt() do
    if q.op === :create
      foreach(r -> m.Result.objects.create(sent(r)...), q.rows)
    elseif q.op === :bulk_insert
      PormG.bulk_insert(m.Result.objects, DataFrame([n => [_keyed_sent(r[n]) for r in q.rows] for n in first.(KEYED.result)]))
    elseif q.op === :update
      keyed_filter(m.Result.objects, q.where).update(sent(q.sets)...)
    elseif q.op === :save
      for row in m.Result.objects.filter("id__@in" => q.other).list()
        foreach(((k, v),) -> setproperty!(row, k, _keyed_sent(v)), q.sets); row.save()
      end
    elseif q.op === :bulk_update
      columns = first.(q.sets)
      frame = DataFrame([:id => q.other; [k => fill(_keyed_sent(v), length(q.other)) for (k, v) in q.sets]])
      PormG.bulk_update(m.Result.objects, frame; columns = String.(columns), match_on = ["id"])
    elseif q.op === :delete
      h = model(m, q.table).objects.filter(KEYED_NAMES[q.table] => q.key)
      q.reader === :row ? h.first().delete() : h.delete()
    else
      driver = m.Driver.objects.get("code" => q.key)
      getproperty(driver.teams, q.op)((q.reader === :row ? [m.Team.objects.get("code" => x) for x in q.other] : q.other)...)
    end
    true
  end
  (done isa Broken || done isa Refused) && return answer(string(q.op), done, "a write")
  return answer("$(q.op): the tables", keyed_stored(t), keyed_form(want))
end

function random_keyed(rng, tables::Tables)
  op = rand(rng, (:filter, :filter, :filter, :related, :create, :bulk_insert, :update, :save, :bulk_update, :delete, :delete, :add, :remove))
  held(table, column) = [r[column] for r in tables[table] if r[column] !== N]
  choices = Dict(:driver => held(:driver, :code), :team => [held(:team, :code); N], :race => [held(:race, :day); N], :licence => [held(:driver, :licence); N], :points => collect(0:3))
  where = [keyed_leaf(rng) for _ in 1:rand(rng, 1:2)]
  sets = [k => rand(rng, choices[k]) for k in shuffle(rng, [:driver, :team, :race, :licence, :points])[1:rand(rng, 1:3)]]
  rows = [Row(:id => 100 + i, (k => rand(rng, v) for (k, v) in sort!(collect(choices); by = first))...) for i in 1:rand(rng, 1:3)]
  table = rand(rng, isempty(tables[:profile]) ? (:driver, :team, :race) : (:driver, :team, :race, :profile))
  ids = held(:result, :id)
  key = op === :delete ? rand(rng, filter(!=(DEFAULT_TEAM), held(table, Symbol(KEYED_NAMES[table])))) : rand(rng, held(:driver, :code))
  other = op in (:add, :remove) ? unique([rand(rng, held(:team, :code)) for _ in 1:rand(rng, 1:2)]) : shuffle(rng, ids)[1:rand(rng, 1:length(ids))]
  return (; op, table, where, sets, rows, key, other, reader = rand(rng, (:row, :value)))
end

FAMILIES[:key_types] = (; target = keyed_target, tables = keyed_tables, fill = fill_keyed, random = random_keyed, check = check_keyed, refill = true, drop = drop_keyed, sample = 40)
