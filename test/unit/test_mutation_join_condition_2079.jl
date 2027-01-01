"""
An update() or delete() whose join condition no filter reads is refused (#2079, rule 4).

`on("driver", "nationality" => "Brazilian")` says which driver is attached to a qualifying row. With a NOT NULL key the join is
INNER and the other rows leave; with a nullable one it is LEFT and they stay, so one `delete()` removed the Brazilians' pole
positions on one schema and every pole position on the other, with no error.

    julia --project=test/integration test/unit/test_mutation_join_condition_2079.jl
"""

using Test
using PormG
using PormG: UnsafeMutationError, QueryBuildError
using PormG.QueryBuilder: F, Q, Qor, Joined, Exists, OuterRef
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

# The same tables under two model sets: the keys NOT NULL, and nullable.
for (name, null) in ((:MutationJoinNN, false), (:MutationJoinNU, true))
  @eval module $name
  import PormG.Models
  Team = Models.Model("pormg_mj_team", id = Models.IDField(), name = Models.CharField(max_length = 20))
  Driver = Models.Model("pormg_mj_driver", id = Models.IDField(), nationality = Models.CharField(max_length = 20), wins = Models.IntegerField(default = 0),
    team = Models.ForeignKey(Team, null = true, db_constraint = false), races = Models.ManyToManyField("Race", through = "Qualifying", related_name = "drivers"))
  Race = Models.Model("pormg_mj_race", id = Models.IDField(), year = Models.IntegerField())
  Qualifying = Models.Model("pormg_mj_qualifying", id = Models.IDField(), position = Models.IntegerField(), mark = Models.IntegerField(default = 0),
    driver = Models.ForeignKey(Driver, related_name = "laps", null = $null, on_delete = "DO_NOTHING", db_constraint = false),
    race = Models.ForeignKey(Race, related_name = "laps", null = $null, on_delete = "DO_NOTHING", db_constraint = false))
  Models.@models Team Driver Race Qualifying
  end
end

@testset "a mutation never guesses what a join condition means (#2079)" begin
  pool = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(mktempdir(), "mutation_join.sqlite"); pool_size = 2)
  sets = ((MutationJoinNN, "mutation_join_nn"), (MutationJoinNU, "mutation_join_nu"))
  sql(s) = PormG.ConnectionPool.fetch(pool, s)
  ids(s) = [r[1] for r in sql(s)]
  for (M, key) in sets
    PormG.config[key] = PormG.Configuration.Settings(change_data = true, db_def_folder = key, connections = pool)
    PormG.Models.set_models(M, key)
  end
  foreach(sql, ("CREATE TABLE pormg_mj_team (id INTEGER PRIMARY KEY, name TEXT)", "CREATE TABLE pormg_mj_driver (id INTEGER PRIMARY KEY, nationality TEXT, wins BIGINT, team BIGINT)",
    "CREATE TABLE pormg_mj_race (id INTEGER PRIMARY KEY, year BIGINT)",
    "CREATE TABLE pormg_mj_qualifying (id INTEGER PRIMARY KEY, position BIGINT, mark BIGINT, driver BIGINT, race BIGINT)"))
  # Senna (1) and Piquet (2) are Brazilian, Prost (3) French, and nobody raced as 4. Poles: laps 10 (Senna), 11 (Prost), 12 (Piquet).
  function fill()
    foreach(t -> sql("DELETE FROM pormg_mj_$t"), ("team", "driver", "race", "qualifying"))
    foreach(sql, ("INSERT INTO pormg_mj_team VALUES (1, 'McLaren')", "INSERT INTO pormg_mj_driver VALUES (1, 'Brazilian', 0, 1), (2, 'Brazilian', 0, NULL), (3, 'French', 0, 1), (4, 'Brazilian', 0, NULL)",
      "INSERT INTO pormg_mj_race VALUES (1, 1988), (2, 1990)", "INSERT INTO pormg_mj_qualifying VALUES (10, 1, 0, 1, 1), (11, 1, 0, 3, 2), (12, 1, 0, 2, 2), (13, 2, 0, 1, 2)"))
  end
  # The laps, and the drivers, the call deletes and the ones it updates; the error when it is refused.
  function touched(build, M, table, column)
    fill(); before = ids("SELECT id FROM $table ORDER BY id")
    deleted = try build().delete(allow_delete_all = true); setdiff(before, ids("SELECT id FROM $table")) catch e; e end
    fill()
    updated = try build().update(column => 7); ids("SELECT id FROM $table WHERE $column = 7 ORDER BY id") catch e; e end
    return deleted, updated
  end
  laps(build, M) = touched(build, M, "pormg_mj_qualifying", "mark")
  drivers(build, M) = touched(build, M, "pormg_mj_driver", "wins")
  refused((deleted, updated)) = deleted isa UnsafeMutationError && updated isa UnsafeMutationError
  poles(M) = M.Qualifying.objects.filter("position" => 1)
  brazilian = "nationality" => "Brazilian"
  try
    # ─────────────────────────────────────────────────────────────────────────────
    # What: the issue's call, and every spelling of it, is refused over both keys, before any statement runs.
    # Expected SQL: none. The message names the path and the filter to write; that filter touches the two Brazilian poles.
    # Why: the same call deleted laps 10 and 12 with a NOT NULL key and 10, 11 and 12 with a nullable one.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "no filter reads the join and no type is stated" begin
      for (M, _) in sets
        for q in (() -> poles(M).on("driver", brazilian), () -> poles(M).on("driver", Q(brazilian)), () -> poles(M).filter("driver__@gt" => 0).on("driver", brazilian),
                  () -> poles(M).cjoin("driver" => "Driver", filters = [brazilian], warn = false), () -> M.Qualifying.objects.filter("position" => 1).on("driver", brazilian).on("race", "year" => 1988, join_type = "INNER"),
                  () -> poles(M).on("driver__team", "name" => "McLaren"), () -> poles(M).on("driver", brazilian, join_type = "LEFT"))
          @test refused(laps(q, M))
        end
        @test refused(drivers(() -> M.Driver.objects.filter("id__@lt" => 9).on("laps", "position" => 1), M))
        @test refused(drivers(() -> M.Driver.objects.filter("id__@lt" => 9).on("laps__race", "year" => 1988), M))
        e = try M.Qualifying.objects.filter("position" => 1).on("driver", brazilian).delete(); nothing catch e; e end
        msg = replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "")
        @test occursin("on(\"driver\", …)", msg) && occursin(".filter(\"driver__nationality\" => value)", msg) && occursin("join_type = \"INNER\"", msg)
        @test !occursin("Brazilian", msg)
        # Nothing matched: still refused, so the answer does not depend on the rows.
        fill(); @test_throws UnsafeMutationError M.Qualifying.objects.filter("position" => 99).on("driver", brazilian).delete()
        @test_throws UnsafeMutationError poles(M).on("driver", brazilian).update("mark" => F("driver__wins"))
        @test laps(() -> poles(M).filter("driver__nationality" => "Brazilian"), M) == ([10, 12], [10, 12])
      end
    end

    # ─────────────────────────────────────────────────────────────────────────────
    # What: a filter that renders no column of the joined row reads nothing, and the message never names a filter that takes more
    #   rows than the condition did.
    # Expected SQL: none; an empty `__@nin` list is `(1 = 1)`.
    # Why: the list is often data, and with it empty the call deleted every pole position again. The message left out a `Qor`.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "an empty list, and what the message may say" begin
      for (M, _) in sets
        @test refused(laps(() -> poles(M).on("driver", brazilian).filter("driver__nationality__@nin" => String[]), M))
        @test laps(() -> poles(M).on("driver", brazilian).filter("driver__nationality__@in" => String[]), M) == ([], [])
        for conditions in ((brazilian, Qor("wins" => 5, "wins" => 6)), (brazilian, F("wins") > 3), ("team__@isnull" => true,), (Q(brazilian),))
          e = try poles(M).on("driver", conditions...).delete(); nothing catch e; e end
          msg = replace(sprint(showerror, e), r"\e\[[0-9;]*m" => "")
          @test e isa UnsafeMutationError && occursin("State join_type = \"INNER\"", msg) && !occursin(".filter(", msg)
        end
        # An empty `__@in` list matches nothing, in a `Q` too. An INNER beside the link's field gives way to a LEFT stated later or before.
        @test laps(() -> poles(M).on("driver", brazilian).filter(Q("driver__nationality__@in" => String[])), M) == ([], [])
        link(q) = q.cjoin("driver" => "Driver", filters = [brazilian], field = PormG.Models.ForeignKey(M.Driver; pk_field = "id"), join_type = "INNER", warn = false)
        @test refused(laps(() -> link(poles(M)).on("driver", join_type = "LEFT"), M)) && refused(laps(() -> link(poles(M).on("driver", join_type = "LEFT")), M))
        e = try poles(M).cjoin("driver" => "Driver", filters = [brazilian], warn = false).delete(); nothing catch e; e end
        @test occursin("a default the call does not show", sprint(showerror, e))
      end
      # On PostgreSQL an empty list is bound as an array, `<> ALL($1)`, and the column is printed: it reads no row there either.
      let (M, back) = first(sets)
        PormG.Configuration.register_offline("mutation_join_pg"; adapter = :postgres)
        PormG.Models.set_models(M; key = "mutation_join_pg")
        @test_throws UnsafeMutationError poles(M).on("driver", brazilian).filter("driver__nationality__@nin" => String[]).update("mark" => 7, show_query = :sql)
        @test occursin("<> ALL", poles(M).on("driver", brazilian, join_type = "INNER").filter("driver__nationality__@nin" => String[]).update("mark" => 7, show_query = :sql))
        PormG.Models.set_models(M, back); delete!(PormG.config, "mutation_join_pg")
      end
    end

    # ─────────────────────────────────────────────────────────────────────────────
    # What: a stated INNER, and a filter that reads the joined row, run, and touch the same rows over both keys.
    # Expected SQL: … INNER JOIN driver … ON … AND nationality = ?; LEFT JOIN where the filter must see a row with no match.
    # Why: each says by itself which rows it means. `@isnull => true` is the rows with no match, and a Qor arm adds to them.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "stated, or read by a filter" begin
      for (M, _) in sets
        inner(q) = q.on("driver", brazilian, join_type = "INNER")
        @test laps(() -> inner(poles(M)), M) == ([10, 12], [10, 12])
        @test laps(() -> inner(M.Qualifying.objects.filter("position__@gt" => 0)), M) == ([10, 12, 13], [10, 12, 13])
        @test laps(() -> poles(M).cjoin("driver" => "Driver", filters = [brazilian], join_type = "INNER", warn = false), M) == ([10, 12], [10, 12])
        @test laps(() -> poles(M).on("driver", brazilian).on("driver__team", join_type = "INNER"), M) == ([10], [10])   # Piquet has no team, and no team no driver
        # The join type given beside the link's own field, which has no `how`.
        link(null) = poles(M).cjoin("driver" => "Driver", filters = [brazilian], field = PormG.Models.ForeignKey(M.Driver; pk_field = "id", null), join_type = null ? "LEFT" : "INNER", warn = false)
        @test laps(() -> link(false), M) == ([10, 12], [10, 12]) && refused(laps(() -> link(true), M))
        # An alias that is needed needs the rows its ON clause names, an alias or a path.
        d = [Joined("d", "id") == F("driver"), Joined("d", "nationality") => "Brazilian"]
        t(on) = (; alias = "t", on = [Joined("t", "id") == on])
        @test laps(() -> poles(M).cjoin_on("Driver"; alias = "d", on = d, join_type = "LEFT").cjoin_on("Team"; t(Joined("d", "team"))...), M) == ([10], [10])
        @test laps(() -> poles(M).cjoin_on("Driver"; alias = "d", on = d, join_type = "LEFT").cjoin_on("Team"; t(Joined("d", "team"))..., join_type = "LEFT").filter(Joined("t", "name") => "McLaren"), M) == ([10], [10])
        @test laps(() -> poles(M).on("driver", brazilian).cjoin_on("Team"; t(F("driver__team"))...), M) == ([10], [10])
        @test laps(() -> poles(M).on("driver", join_type = "LEFT"), M) == ([10, 11, 12], [10, 11, 12])                  # no condition to lose
        @test laps(() -> poles(M).on("driver", brazilian).filter("driver__wins" => 0), M) == ([10, 12], [10, 12])
        @test laps(() -> poles(M).on("driver", brazilian).filter("driver__team__name" => "McLaren"), M) == ([10], [10])
        # Drivers on their poles: Senna, Prost and Piquet have one, 4 has none.
        D(M) = M.Driver.objects.filter("id__@lt" => 9).on("laps", "position" => 1)
        @test drivers(() -> D(M).filter("laps__id__@isnull" => true), M) == ([4], [4])
        @test drivers(() -> D(M).filter("laps__race__year" => 1990), M) == ([2, 3], [2, 3])
        @test drivers(() -> D(M).filter("races__year" => 1990), M) == ([2, 3], [2, 3])                                 # the many-to-many reads the same link row (#2067)
        @test drivers(() -> D(M).filter(Qor("nationality" => "French", "laps__race__year" => 1988)), M) == ([1, 3], [1, 3])
      end
      # Where the rows with no match depend on the key, the filter that reads the join still decides: laps of no Brazilian.
      @test laps(() -> poles(MutationJoinNU).on("driver", brazilian).filter("driver__id__@isnull" => true), MutationJoinNU) == ([11], [11])
      @test laps(() -> poles(MutationJoinNN).on("driver", brazilian).filter("driver__id__@isnull" => true), MutationJoinNN) == ([], [])
    end

    # ─────────────────────────────────────────────────────────────────────────────
    # What: `cjoin_on` is INNER by its own default, so it runs; a LEFT one that no filter reads is refused.
    # Why: no change to a model can turn that default into a LEFT.
    # ─────────────────────────────────────────────────────────────────────────────
    @testset "cjoin_on" begin
      on = [Joined("d", "id") == F("driver"), Joined("d", "nationality") => "Brazilian"]
      for (M, _) in sets
        @test laps(() -> poles(M).cjoin_on("Driver", alias = "d", on = on), M) == ([10, 12], [10, 12])
        @test refused(laps(() -> poles(M).cjoin_on("Driver", alias = "d", on = on, join_type = "LEFT"), M))
        @test laps(() -> poles(M).cjoin_on("Driver", alias = "d", on = on, join_type = "LEFT").filter(Joined("d", "id__@isnull") => true), M) == ([11], [11])
      end
    end
  finally
    foreach(s -> delete!(PormG.config, s[2]), sets)
    PormG.ConnectionPool.close_pool!(pool)
  end
end
