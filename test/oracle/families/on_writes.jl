# `on_writes`: update() and delete() with conditions in `on(…)` and `cjoin_on`, on the oracle's own tables (#2079, rule 4).
#
# What the documentation says, and this works out from the rows:
#   - a condition in `on(path, …)` chooses the row attached; the join's type says whether a row with none stays: a stated type,
#     else LEFT below a LEFT, over a nullable key, and where a NULL test or an OR arm must see the row with no match, else INNER;
#   - a write is refused when no filter reads the row a condition chose, nor one joined onto it, and no INNER is stated there.
# A write refused for that without need, or run where it is due, is a wrong answer like a wrong row.
#
# A write is `(kind, base, where, ons, alias, set)`: `ons` holds `(path, conditions, type or nothing)`, `alias` is `nothing` or
# `(hop, condition, type or nothing, the filter on its column or nothing)`, `set` is `(column, value)`.

# The joins of every path, as `reach!`, with the stated types. `info` holds, by join, the type stated and the conditions.
mutable struct OnJoins
  plan::Plan
  types::Dict{String,String}
  stated::Dict{Int,String}
  conditions::Dict{Int,Vector{Any}}
end
function on_reach!(x::OnJoins, rel; outer = false)
  plan, at, table, left, path = x.plan, 0, x.plan.base, false, ""
  for s in segments(rel)
    path = _dot(path, s)
    hops = RELATIONS[table][s]
    for hop in hops
      derived_left = left || hop.nullable
      j = findfirst(y -> y.parent == at && y.hop.from === hop.from && y.hop.table === hop.table && y.hop.to === hop.to, plan.joins)
      if j === N
        push!(plan.joins, Join(at, hop, !derived_left, outer, hop.outward, false)); j = length(plan.joins)
      else
        plan.joins[j].inner |= !derived_left; plan.joins[j].outer |= outer; plan.joins[j].outward |= hop.outward
      end
      type = length(hops) == 1 ? get(x.types, path, nothing) : nothing       # `on()` names no many-to-many
      type === nothing || (x.stated[j] = type)
      left = type === nothing ? derived_left : type == "LEFT"
      at, table = j, hop.table
    end
  end
  return at
end
function on_read!(x::OnJoins, c, read::Set{Int}, in_or = false)
  visit(p, outer) = push!(read, on_reach!(x, split_path(p)[1]; outer))
  c[1] === :and ? foreach(y -> on_read!(x, y, read, in_or), c[2:end]) : c[1] === :or ? foreach(y -> on_read!(x, y, read, true), c[2:end]) :
  c[1] === :exists ? foreach(p -> visit(p[2], in_or), c[4]) : c[1] === :in ? visit(c[2], in_or) :
  c[1] === :cmp ? foreach(p -> visit(p, in_or), (c[2], c[4])) : visit(c[1], in_or || null_test(c[2], c[3]))
end
on_holds(row, c) = c[1] === :or ? _or3([on_holds(row, x) for x in c[2:end]]) : compare(c[2], row[Symbol(c[1])], c[3])

"`(keys of the rows the write touches, whether it is refused)`."
function on_answer(w, tables::Tables)
  x = OnJoins(Plan(w.base, Join[]), Dict(p => t for (p, _, t) in w.ons if t !== nothing), Dict{Int,String}(), Dict{Int,Vector{Any}}())
  read = Set{Int}()
  foreach(c -> on_read!(x, c, read), w.where)
  on_of = Int[]
  for (path, conditions, _) in w.ons
    j = on_reach!(x, path); push!(on_of, j)
    append!(get!(() -> Any[], x.conditions, j), conditions)
  end
  joins = x.plan.joins
  needed = union(read, [j for (j, t) in x.stated if t == "INNER"])
  for j in length(joins):-1:1; j in needed && push!(needed, joins[j].parent); end
  refused = any(i -> !isempty(w.ons[i][2]) && !(on_of[i] in needed), eachindex(w.ons)) || (w.alias !== nothing && w.alias[3] == "LEFT" && w.alias[4] === nothing)
  # the types, a parent before its children
  follows, promoted, keeps = Set{Int}(), Set{Int}(), Bool[]
  for (j, join) in enumerate(joins)
    type = get(x.stated, j, nothing)
    left = type !== nothing ? type == "LEFT" : join.parent in follows || !join.inner
    left && (type !== nothing || join.parent in follows) && push!(follows, j)
    if type === nothing && ((join.outer && join.outward) || join.parent in promoted)
      push!(promoted, j); left = true
    end
    push!(keeps, left)
  end
  rows = [Any[r] for r in tables[w.base]]
  for (j, join) in enumerate(joins)
    next = Vector{Any}[]
    for row in rows
      from = row[join.parent+1]
      key = from === N ? N : from[join.hop.from]
      hits = key === N ? Row[] : [r for r in tables[join.hop.table] if r[join.hop.to] == key && all(c -> on_holds(r, c) === true, get(x.conditions, j, ()))]
      isempty(hits) && keeps[j] && push!(next, [row; N])
      append!(next, [[row; h] for h in hits])
    end
    rows = next
  end
  kept = [r for r in rows if all(c -> holds(x.plan, tables, r, c) === true, w.where)]
  if w.alias !== nothing
    hop, condition, type, filter = w.alias
    kept = Base.filter(kept) do r
      hits = [y for y in tables[hop.table] if r[1][hop.from] !== N && y[hop.to] == r[1][hop.from] && on_holds(y, condition) === true]
      reads(y) = filter === nothing || compare(filter[2], y === N ? N : y[Symbol(filter[1])], filter[3]) === true
      isempty(hits) ? type == "LEFT" && reads(N) : any(reads, hits)
    end
  end
  return Set(r[1][:id] for r in kept), refused
end

function on_query(t::Target, w)
  m = t.m
  h = model(m, w.base).objects
  for c in w.where; h = h.filter(condition(m, c)); end
  for (path, conditions, type) in w.ons
    given = [condition(m, c) for c in conditions]
    h = type === nothing ? h.on(path, given...) : h.on(path, given...; join_type = type)
  end
  if w.alias !== nothing
    hop, (column, op, value), type, filter = w.alias
    on = [PormG.QueryBuilder.Joined("j", String(hop.to)) == F(String(hop.from)), PormG.QueryBuilder.Joined("j", _key(column, op)) => value]
    target = uppercasefirst(String(hop.table))
    h = type === nothing ? h.cjoin_on(target; alias = "j", on) : h.cjoin_on(target; alias = "j", on, join_type = type)
    filter === nothing || (h = h.filter(PormG.QueryBuilder.Joined("j", _key(filter[1], filter[2])) => filter[3]))
  end
  return h
end

function check_on_write(t::Target, w, tables::Tables)
  ids, refused = on_answer(w, tables)
  want = copied(tables)
  if w.kind === :delete
    remove!(want, w.base, ids, Dict{Symbol,Int}())
  else
    for r in want[w.base]; r[:id] in ids && (r[w.set[1]] = w.set[2]); end
  end
  got = attempt(() -> (h = on_query(t, w); w.kind === :delete ? h.delete() : h.update(String(w.set[1]) => w.set[2]); true))
  after = stored(t)
  unsafe = got isa Refused && startswith(got.why, "UnsafeMutationError")
  none = Tuple{String,Any,Any}[]
  if got isa Refused || (got isa Broken && occursin("1093", got.why))        # MySQL's refusal to read the table it writes
    after == stored_form(tables) || return ([("a refused write changed rows", differs(after, stored_form(tables)), got.why)], false, "")
    unsafe && !refused && return ([("refused without need", got.why, ids)], false, "")
    return (none, false, got isa Refused ? reason(got) : "error 1093")
  end
  got isa Broken && return ([(string(w.kind), got.why, ids)], false, "")
  refused && return ([("run, and nothing says which rows", differs(after, stored_form(tables)), "a refusal")], false, "")
  after == stored_form(want) || return ([("$(w.kind): the tables", differs(after, stored_form(want))...)], false, "")
  return (none, true, "")
end

function random_on_write(rng, tables::Tables)
  base = rand(rng, (:driver, :driver, :race, :result, :testday, :team, :sponsor, :circuit, :note, :contract))
  plain(table) = sort!([s for (s, hops) in RELATIONS[table] if length(hops) == 1])
  leaf(table) = ((c, type, _) = rand(rng, [x for x in COLUMNS[table] if !haskey(KEYS, (table, x[1]))]); random_leaf(rng, String(c), type))
  ons, paths = Any[], Any[("", base)]
  for _ in 1:rand(rng, (1, 1, 1, 2))
    path, table = "", base
    for _ in 1:rand(rng, (1, 1, 2)); s = rand(rng, plain(table)); path = _dot(path, s); table = RELATIONS[table][s][1].table; end
    any(o -> o[1] == path, ons) && continue
    conditions = rand(rng) < 0.1 ? Any[] : rand(rng) < 0.2 ? Any[(:or, leaf(table), leaf(table))] : Any[leaf(table) for _ in 1:rand(rng, (1, 1, 2))]
    type = isempty(conditions) ? rand(rng, ("INNER", "LEFT")) : rand(rng, (nothing, nothing, "INNER", "INNER", "LEFT"))
    push!(ons, (path, conditions, type)); push!(paths, (path, table), (path, table))
  end
  # a many-to-many through the same link row, and whatever else a filter may read
  for (s, hops) in sort!(collect(RELATIONS[base]); by = first); length(hops) == 2 && rand(rng) < 0.3 && push!(paths, (s, hops[2].table)); end
  where = Any[random_condition(rng, base, rand(rng) < 0.25 ? paths[1:1] : paths; subqueries = rand(rng) < 0.3) for _ in 1:rand(rng, 1:2)]
  alias = nothing
  if rand(rng) < 0.25
    hop = RELATIONS[base][rand(rng, plain(base))][1]
    alias = (hop, leaf(hop.table), rand(rng, (nothing, "INNER", "LEFT", "LEFT")), rand(rng) < 0.6 ? leaf(hop.table) : nothing)
    rand(rng) < 0.5 && empty!(ons)
  end
  numbers = [c for (c, type, _) in COLUMNS[base] if type === :int && c !== :id && !haskey(KEYS, (base, c)) && (base, c) !== (:driver, :number)]
  kind = isempty(numbers) ? :delete : rand(rng, (:update, :delete))
  return (; kind, base, where, ons, alias, set = kind === :delete ? nothing : (rand(rng, numbers), rand(rng, 10:12)))
end

FAMILIES[:on_writes] = (; target, tables = random_tables, fill = fill!, random = random_on_write, check = check_on_write, refill = true, drop = drop_tables, sample = 12)
