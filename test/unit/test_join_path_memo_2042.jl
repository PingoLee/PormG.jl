"""
Unit coverage for #2042: a build remembers what a relation path resolved to, so the next column, filter or order term
behind it looks up only its last segment (`memo_relation`, `src/querybuilder/memos.jl`).

Two things can go wrong with such a memo, and neither shows on an ordinary list page:

  - two references that SPELL the same path but are different relations share an entry (a CTE named after a ForeignKey, a CTE
    whose name holds `__`, a subquery's own joins), and a column is read from the wrong table;
  - a later reach is not noted. A reach says who needs the join (a projection, a filter, an OR arm, an ON clause), and
    the cardinality check (#1002) and the LEFT promotion (#1367) read it: the SQL would keep its aliases and lose rows,
    or a refused query would build.

Every SQL text below was produced by the code before the memo and is compared byte for byte. Rendered on a PostgreSQL
mock; no database.
"""
# julia --project=test/integration test/unit/test_join_path_memo_2042.jl

using Test
using PormG
using PormG.Models
using PormG.QueryBuilder: Qor
using PormG.Functions: Count, Sum
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct JpmMockPostgres <: PormG.PormGPostgres end
PormG.config["jpm2042_mock"] = PormG.Configuration.Settings(
  connections = JpmMockPostgres(), change_data = true, db_def_folder = "jpm2042_mock")

# `mentorid` is the self-relation; a driver's `results` is the to-many hop over a NOT NULL key; `sponsors` a ManyToMany;
# `equipé` a ForeignKey whose name ends in a letter of two bytes.
module JpmModels
import PormG
import PormG.Models
Sponsor = Models.Model("jpm_sponsor", sponsorid = Models.IDField(), name = Models.CharField())
Circuit = Models.Model("jpm_circuit", circuitid = Models.IDField(), name = Models.CharField(), country = Models.CharField())
Race = Models.Model("jpm_race", raceid = Models.IDField(), name = Models.CharField(), year = Models.IntegerField(),
  circuitid = Models.ForeignKey(Circuit, pk_field = "circuitid", on_delete = "CASCADE", related_name = "races"))
Driver = Models.Model("jpm_driver", driverid = Models.IDField(), forename = Models.CharField(), surname = Models.CharField(),
  code = Models.CharField(), number = Models.IntegerField(),
  mentorid = Models.ForeignKey("Driver", pk_field = "driverid", on_delete = "SET_NULL", null = true, related_name = "pupils"),
  sponsors = Models.ManyToManyField(Sponsor, related_name = "drivers"))
Result = Models.Model("jpm_result", resultid = Models.IDField(), points = Models.FloatField(), grid = Models.IntegerField(),
  raceid = Models.ForeignKey(Race, pk_field = "raceid", on_delete = "CASCADE", related_name = "results"),
  driverid = Models.ForeignKey(Driver, pk_field = "driverid", on_delete = "CASCADE", related_name = "results"))
Pitstop = Models.Model("jpm_pitstop", pitstopid = Models.IDField(), lap = Models.IntegerField(),
  equipé = Models.ForeignKey(Driver, pk_field = "driverid", on_delete = "CASCADE", related_name = "arrêté"))
# Linked by the driver's car number, which the target does not declare unique.
Penalty = Models.Model("jpm_penalty", penaltyid = Models.IDField(), reason = Models.CharField(),
  number = Models.ForeignKey(Driver, pk_field = "number", on_delete = "CASCADE", related_name = "penalties"))
Models.@models Sponsor Circuit Race Driver Result Pitstop Penalty
PormG.Models.set_models(@__MODULE__, "jpm2042_mock")
end
const JM = JpmModels

_jpm_sql(q) = replace(q.list(show_query = :sql), r"\s+" => " ")
_jpm_outcome(build) = try; _jpm_sql(build()); catch e; string(typeof(e), ": ", replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "")); end

# (what must stay apart or be noted again, the query, its SQL before the memo)
const _JPM_CASES = include(joinpath(@__DIR__, "fixtures", "join_path_memo_2042_expected.jl"))

function _jpm_query(name::Symbol)
  if name === :one_join_many_columns
    return JM.Result.objects.filter("driverid__code" => "HAM", "raceid__circuitid__country" => "Italy").
      values("resultid", "driverid__surname", "driverid__forename", "raceid__circuitid__name", "raceid__name", "raceid__circuitid__country").
      order_by("driverid__number", "-raceid__year")
  elseif name === :cjoin_on_alias
    # An alias spelled as the ForeignKey's own path, in both spellings, beside the ForeignKey's join.
    q = JM.Result.objects.values("driverid__surname", "other" => Joined("driverid", "surname"), "driverid__code", "other_code" => Joined("driverid", "code"))
    return q.cjoin_on("Driver", alias = "driverid", on = [Joined("driverid", "number") == F("grid")])
  elseif name === :joined_two_aliases
    q = JM.Result.objects.values("a" => Joined("d1", "surname"), "b" => Joined("d2", "surname"), "c" => Joined("d1", "code"), "driverid__surname")
    q = q.cjoin_on("Driver", alias = "d1", on = [Joined("d1", "driverid") == F("driverid")])
    return q.cjoin_on("Driver", alias = "d2", on = [Joined("d2", "number") == Joined("d1", "number")])
  elseif name === :cte_column
    # A CTE of the related model, joined on the same key, with columns of the same names.
    best = JM.Driver.objects.filter("number__@lte" => 10).values("driverid", "surname", "code")
    return JM.Result.objects.with("best" => best, join_field = "driverid" => "driverid").
      values("driverid__surname", "cte_surname" => CTE("best", "surname"), "driverid__code", "cte_code" => CTE("best", "code"))
  elseif name === :cte_named_as_the_key
    # Named after the ForeignKey: only `CTE(…)` can be written, and it must not find the key's own entry.
    best = JM.Driver.objects.filter("number__@lte" => 10).values("driverid", "surname", "code")
    q = JM.Result.objects.with("driverid" => best, join_field = "driverid" => "driverid")
    return q.values("resultid", "cte_surname" => CTE("driverid", "surname"), "cte_code" => CTE("driverid", "code")).on("driverid", "number__@gte" => 3)
  elseif name === :cte_name_with_the_separator
    # `ev`'s own `mentorid__surname`, and a column of the CTE named `ev__mentorid`.
    low = JM.Driver.objects.filter("number__@lte" => 10).values("driverid", "mentorid")
    other = JM.Driver.objects.filter("number__@gt" => 10).values("driverid", "code")
    return JM.Result.objects.with("ev" => low, join_field = "driverid" => "driverid").with("ev__mentorid" => other, join_field = "grid" => "driverid").
      values("a" => CTE("ev", "mentorid__surname"), "b" => CTE("ev__mentorid", "code"), "c" => CTE("ev", "mentorid__code"))
  elseif name === :cross_joined_cte_unknown_column
    c = JM.Driver.objects.values("driverid", "surname")
    return JM.Result.objects.with("c" => c).filter("driverid" => CTE("c", "driverid")).values("a" => CTE("c", "surname"), "b" => CTE("c", "nope"))
  elseif name === :accented_relation
    return JM.Pitstop.objects.filter("equipé__mentorid__code" => "PRO").values("lap", "equipé__surname", "equipé__code", "equipé__mentorid__surname")
  elseif name === :accented_accessor
    return JM.Driver.objects.values("surname", "arrêté__lap", "arrêté__pitstopid")
  elseif name === :subquery_scope
    inner = JM.Result.objects.filter("driverid" => OuterRef("driverid"), "raceid__year" => 2020, "raceid__name" => OuterRef("raceid__name"))
    return JM.Result.objects.filter("raceid__year" => 2021, Exists(inner)).values("raceid__name", "raceid__year")
  elseif name === :forced_join_type
    # The stated join type holds for the path and for the hop after it, whichever column reaches them first.
    q = JM.Result.objects.filter("raceid__year" => 2021).values("raceid__name", "raceid__circuitid__name", "raceid__circuitid__country")
    return q.on("raceid", join_type = "LEFT")
  elseif name === :forced_beside_derived
    q = JM.Driver.objects.values("mentorid__surname", "mentorid__code", "results__grid", "results__points")
    return q.on("mentorid", join_type = "INNER")
  elseif name === :self_relation
    return JM.Driver.objects.filter("mentorid__mentorid__code" => "SEN", "mentorid__code" => "PRO").
      values("surname", "mentorid__surname", "mentorid__mentorid__surname", "mentorid__forename", "pupils__surname", "pupils__code")
  elseif name === :or_arm_after_projection
    # The projection joins the reverse path INNER; the OR arm that reads it again needs the driver with no result.
    return JM.Driver.objects.values("surname", "results__grid").filter(Qor("surname" => "Senna", "results__points__@gte" => 25.0))
  elseif name === :isnull_after_projection
    return JM.Driver.objects.values("surname", "results__grid").filter("results__resultid__@isnull" => true)
  elseif name === :or_arm_two_hops
    # Both hops must become LEFT: a circuit with no race, and a race with no result.
    return JM.Circuit.objects.values("name", "races__results__grid").filter(Qor("name" => "Spa", "races__results__points" => 1.0))
  elseif name === :cjoin_on_over_a_non_unique_key
    # A forward link to a column that is not unique repeats rows as a reverse one does, and the ON clause that reads it again
    # is refused, though `distinct()` excuses the filter.
    q = JM.Penalty.objects.filter("number__surname" => "Senna").values("reason").distinct()
    return q.cjoin_on("Race", alias = "r", on = [Joined("r", "name") == F("number__code")])
  elseif name === :separator_in_the_path
    return JM.Pitstop.objects.values("lap", "equipé__mentorid__surname").filter("equipé\x1fmentorid__code" => "PRO")
  elseif name === :or_arm_through_m2m
    return JM.Driver.objects.values("surname", "sponsors__name").filter(Qor("surname" => "Senna", "sponsors__sponsorid" => 1))
  elseif name === :two_filters_aggregate
    # Neither filter declares the to-many join, so the count is refused, as with one.
    return JM.Driver.objects.filter("results__points__@gte" => 1.0, "results__grid" => 1).values("code", "n" => Count("driverid"))
  elseif name === :projection_then_filter_aggregate
    return JM.Driver.objects.filter("results__points__@gte" => 1.0).values("results__grid", "n" => Count("driverid"))
  elseif name === :filter_then_order_aggregate
    return JM.Driver.objects.filter("results__points__@gte" => 1.0).values("code", "n" => Count("driverid")).order_by("results__grid")
  elseif name === :projection_after_an_outer_reference
    # The subquery reaches `results` to correlate; the projection after it asks for the rows, so the query stands.
    return JM.Driver.objects.values("n" => Subquery(JM.Race.objects.filter("year" => OuterRef("results__grid")).values("name").limit(1)), "results__points")
  elseif name === :cjoin_on_after_a_filter
    # `distinct()` excuses the filter's to-many join and never the ON clause's, which names the same one.
    q = JM.Driver.objects.filter("results__points__@gte" => 1.0).values("surname").distinct()
    return q.cjoin_on("Race", alias = "r", on = [Joined("r", "year") == F("results__grid")])
  elseif name === :unknown_column_after_a_known_one
    return JM.Result.objects.values("driverid__surname", "driverid__nickname")
  elseif name === :relation_after_a_known_column
    return JM.Result.objects.values("driverid__surname", "driverid__results")
  elseif name === :lookup_without_at
    return JM.Result.objects.filter("driverid__surname" => "Senna", "driverid__contains" => "x").values("resultid")
  end
  error("no such case: $name")
end

# What: each reference above that shares a spelling or a path with another, rendered whole; and the refusals of a path whose
#   relation is already known.
# Expected: the text the build gave before the memo (the fixture), aliases, join types and messages included.
# Why: a memo entry answering for another relation reads a column of the wrong table, and a reach that is not noted turns a
#   LEFT JOIN back into an INNER one (the OR cases), refuses a query whose projection asked for the rows, or builds one an ON
#   clause multiplies.
@testset "a remembered path renders what a walked one did: $name" for (name, expected) in _JPM_CASES
  @test _jpm_outcome(() -> _jpm_query(name)) == expected
end

# What: the joins of the cases where two references must not share one, counted and named.
# Expected: the ForeignKey's join and the other relation's are separate rows, and each column reads its own alias.
# Why: the fixture says "as before"; this says what "before" had right, so a regenerated fixture cannot hide a merge.
@testset "relations that share a spelling keep their own joins (#2042)" begin
  joins(name) = length(collect(eachmatch(r" JOIN ", _jpm_sql(_jpm_query(name)))))
  has(name, text) = occursin(text, _jpm_sql(_jpm_query(name)))
  @test joins(:one_join_many_columns) == 3
  @test joins(:cjoin_on_alias) == 2 && has(:cjoin_on_alias, "\"driverid\".\"code\"") && has(:cjoin_on_alias, "\"Tb_1\".\"code\"")
  @test joins(:joined_two_aliases) == 3
  @test joins(:cte_column) == 2 && has(:cte_column, "\"R1_1\".\"code\" as \"driverid__code\"") && has(:cte_column, "\"R1_2\".\"code\" as \"cte_code\"")
  @test joins(:cte_named_as_the_key) == 2
  @test joins(:cte_name_with_the_separator) == 3
  @test joins(:accented_relation) == 2 && joins(:accented_accessor) == 1
  @test joins(:self_relation) == 3
  @test has(:or_arm_after_projection, "LEFT JOIN \"jpm_result\"")
  @test has(:isnull_after_projection, "LEFT JOIN \"jpm_result\"")
  @test has(:forced_join_type, "LEFT JOIN \"jpm_race\"") && has(:forced_join_type, "LEFT JOIN \"jpm_circuit\"")
end

# What: the allocations of a build with one, then five, columns of one related model, beside one and five own columns.
# Expected: each later column behind the join costs no more than an own column plus 25 allocations (it cost 60 more).
# Why: this is the memo's purpose, and nothing else would notice if a change stopped it from being hit: the SQL is the same.
@testset "a later column behind a join does not walk the path again (#2042)" begin
  allocs(cols...) = (f = () -> JM.Result.objects.values(cols...).list(show_query = :sql); f(); f();
                     minimum(Base.gc_alloc_count((@timed f()).gcstats) for _ in 1:5))
  own = (allocs("resultid", "points", "grid") - allocs("resultid")) / 2
  joined = (allocs("driverid__surname", "driverid__forename", "driverid__code", "driverid__number") - allocs("driverid__surname")) / 3
  @test joined <= own + 25
end

# What: the next free alias, over rows and declared aliases that hold numbers, near misses and other names, against the search
#   it replaced: a list of every taken alias, and a string for each number tried.
# Expected: the same alias for each set. A leading zero, a longer base, a suffix or a number past any count takes no number.
# Why: the number is read from the aliases' bytes now (#2042), and a wrong reading gives two tables one alias.
@testset "the next free alias is the one the list gave (#2042)" begin
  QB = PormG.QueryBuilder
  row(a, b) = QB.ModelJoin(a = "x", alias_a = a, key_a = "k", b = "y", alias_b = b, key_b = "k", how = "INNER")
  by_list(rows, alias, reserved) = (taken = vcat([r.alias_a for r in rows], [r.alias_b for r in rows], reserved);
                                    first(string(alias, "_", n) for n in 1:100 if !(string(alias, "_", n) in taken)))
  names = ["Tb", "Tb_1", "Tb_2", "Tb_3", "Tb_10", "Tb_01", "Tb_", "Tb_1x", "Tb_x1", "Tbx1", "Tbx_1", "xTb_1", "tb_1", "Tb__1", "Tb_1_1",
           "R1", "R1_1", "R1_2", "driverid", "Tb_18446744073709551617", "Tb_4294967297", "Tb_\u0661", ""]
  different = Any[]
  for i in eachindex(names), j in eachindex(names), k in (1, 3, 5, 12, 19), alias in ("Tb", "R1", "T")
    rows = QB.JoinRow[row("Tb", names[i]), row(names[j], "Tb_2")]
    got = QB._get_alias_name(rows, alias, [names[k]])
    got == by_list(rows, alias, [names[k]]) || push!(different, (names[i], names[j], names[k], alias, got))
  end
  @test different == []
  @test QB._get_alias_name(QB.JoinRow[], "Tb") == "Tb_1"
  @test QB._get_alias_name(QB.JoinRow[row("Tb", "Tb_$n") for n in 1:12], "Tb", ["Tb_13"]) == "Tb_14"
end

# What: whether a forward link's target column can repeat, for the sole primary key, a unique column, a plain column and
#   each half of a composite key.
# Expected: only a column that identifies one row by itself cannot.
# Why: the primary key is asked first, without the general check (#2042). Answered `true` for half a composite key, a
#   multiplying join would count as to-one, and #74's guard would let an inflated sum through.
@testset "only a whole key makes a forward hop to-one (#2042)" begin
  QB = PormG.QueryBuilder
  link(to, column) = Models.ForeignKey(to, pk_field = column, on_delete = "CASCADE")
  standing = Models.Model("jpm_standing", team = Models.CharField(primary_key = true, max_length = 9), driver = Models.CharField(primary_key = true, max_length = 9),
    code = Models.CharField(unique = true), wins = Models.IntegerField())
  repeats(to, column) = QB._forward_target_not_unique(link(to, column), to)
  @test repeats(JM.Driver, "driverid") == false
  @test repeats(JM.Driver, "number") == true
  @test repeats(standing, "team") == true && repeats(standing, "driver") == true && repeats(standing, "wins") == true
  @test repeats(standing, "code") == false
end
