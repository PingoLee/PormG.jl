# Every writer and every filter of a date and of a timestamp, for #2035. Read by the unit file (on SQLite) and by the
# integration file (on each engine): `calls(m, field, value)` is `(name, call)`, each a call that must refuse `value`, or take it.
module YearRange2035

using PormG
using Dates, TimeZones
import PormG.Models
using PormG.QueryBuilder: F, Q, Qor, Case, When, Value
using DataFrames

function define(mod::Symbol, key::String)
  @eval Main module $mod
  import PormG.Models
  Race = Models.Model("pormg_yr_race", raceid = Models.IDField(generated = false), name = Models.CharField(max_length = 40, null = true),
    date = Models.DateField(null = true), start_at = Models.DateTimeField(null = true))
  Models.@models Race
  end
  m = Base.invokelatest(getglobal, Main, mod)
  Base.invokelatest(PormG.Models.set_models, m, key)
  return m
end

const REFUSED = Dict("date" => Any[Date(0), Date(-5), Date(10000), Date(12024, 5, 6), typemax(Date), typemin(Date), DateTime(12024, 5, 6),
                                   ZonedDateTime(12024, 5, 6, tz"UTC"), "0000-05-06", "12024-05-06", "-0005-01-01"],
                     "start_at" => Any[DateTime(0), DateTime(-5), DateTime(10000), DateTime(12024, 5, 6), typemax(DateTime),
                                       ZonedDateTime(1, 1, 1, tz"UTC+3"), ZonedDateTime(9999, 12, 31, 23, tz"UTC-3"),
                                       "0000-05-06T00:00:00", "12024-05-06T07:08:09", "0001-01-01T00:00:00+03:00"])
const TAKEN = Dict("date" => Any[Date(1), Date(9999, 12, 31), "0001-01-01", "9999-12-31"],
                   "start_at" => Any[DateTime(1), DateTime(9999, 12, 31, 23, 59, 59), "9999-12-31T23:59:59"])

function writers(m, f, v)
  races = m.Race.objects
  one = [(raceid = 90, name = "Monza", date = f == "date" ? v : nothing, start_at = f == "start_at" ? v : nothing)]
  frame = DataFrame(:raceid => [1], Symbol(f) => Any[v])
  return [
    ("create", () -> races.create("raceid" => 91, f => v)),
    ("update", () -> m.Race.objects.filter("raceid" => 1).update(f => v)),
    ("update_or_create", () -> m.Race.objects.update_or_create("raceid" => 92; defaults = Dict{String,Any}(f => v))),
    ("get_or_create", () -> m.Race.objects.get_or_create("raceid" => 93; defaults = Dict{String,Any}(f => v))),
    ("bulk_insert", () -> PormG.bulk_insert(m.Race.objects, one)),
    ("bulk_insert, a DataFrame", () -> PormG.bulk_insert(m.Race.objects, DataFrame(:raceid => [94, 95], Symbol(f) => Any[missing, v]))),
    ("bulk_update", () -> PormG.bulk_update(m.Race.objects, frame, columns = [f])),
    ("save", () -> (r = m.Race.objects.get("raceid" => 1); setproperty!(r, Symbol(f), v); r.save())),
  ]
end
# A literal in an expression meets no column, so its refusal names none. Only values of the column's own type: PormG asks for
# the type of a `Case` that mixes two.
literal(m, f, v) = () -> m.Race.objects.filter("raceid" => 1).update(f => Case(When("raceid" => 1, then = Value(v)), default = F(f)))
is_literal(f, v) = f == "date" ? v isa Date : v isa ZonedDateTime
function filters(m, f, v)
  q(x...) = () -> m.Race.objects.filter(x...).list()
  return [("$(f)", q(f => v)), ("@gt", q("$(f)__@gt" => v)), ("@lte", q("$(f)__@lte" => v)), ("@ne", q("$(f)__@ne" => v)),
          ("@in", q("$(f)__@in" => [v, v])), ("@range", q("$(f)__@range" => [v, v])), ("Q", q(Q(f => v))), ("Qor", q(Qor(f => v, "raceid" => 1))),
          (v isa AbstractString ? [] : [("F(…) <", () -> m.Race.objects.filter(F(f) < v).list())])...]
end
end
