# ==============================================================================
# `prefetch_related` ON A LIVE DATABASE (#2045)
#
# The unit file (`test/unit/test_prefetch_related_2045.jl`) holds the rules and the refusals on SQLite. This one asks
# of each engine what only it can answer: do the rows of the second query equal the rows of today's loop, for the keys
# and values that engine's driver delivers, and how many statements were sent.
#
# Reads the F1 fixture. Its own tables hold a text key and a UUID key (PormG types every foreign key it creates
# `BIGINT`, so those tables are made here); the scratch rows of the shared models are emptied afterwards.
#
#   julia -t auto --project=test/integration test/integration/test_prefetch_related.jl
#   PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_prefetch_related.jl
#   PORMG_DB=db_my julia -t auto --project=test/integration test/integration/test_prefetch_related.jl
# ==============================================================================

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
include(joinpath(@__DIR__, "..", "statement_counter.jl"))
import UUIDs

const _PR_KEY = PORMG_DB_FOLDER
const _PR_TABLES = ("pormg_pr_lap", "pormg_pr_chassis", "pormg_pr_member", "pormg_pr_team")

module PrefetchKeys2045
import PormG.Models
Team = Models.Model("pormg_pr_team", code = Models.CharField(primary_key = true, max_length = 20), name = Models.CharField(max_length = 40))
Member = Models.Model("pormg_pr_member", id = Models.IDField(generated = false), name = Models.CharField(max_length = 40),
    team = Models.ForeignKey(Team, pk_field = "code", null = true, related_name = "members"))
Chassis = Models.Model("pormg_pr_chassis", token = Models.UUIDField(primary_key = true), name = Models.CharField(max_length = 40))
Lap = Models.Model("pormg_pr_lap", id = Models.IDField(generated = false), ms = Models.IntegerField(),
    chassis = Models.ForeignKey(Chassis, pk_field = "token", null = true, related_name = "laps"))
Models.@models Team Member Chassis Lap
end

@testset "prefetch_related ($(PORMG_DB_FOLDER)) (#2045)" begin
    pool = PormG.config[_PR_KEY].connections
    counted = StatementCounter.count_statements
    data(rows) = [getfield(r, :_data) for r in rows]
    # Rows in one order whatever the engine's: an unordered relation has none to compare.
    sorted(rows, key) = sort(data(rows); by = d -> d[key])

    # Runs the loop over plain rows and over prefetched ones: equal rows, two statements, and none while reading.
    function check(query, accessor, order, key)
        plain = query().order_by(order).list()
        looped, loop_sent = counted(() -> [sorted(getproperty(r, accessor).all().list(), key) for r in plain])
        parents, sent = counted(() -> query().order_by(order).prefetch_related(String(accessor)).list())
        got, read_sent = counted(() -> [sorted(getproperty(r, accessor).all().list(), key) for r in parents])
        @test isequal(got, looped)
        @test [[Dict(k => typeof(v) for (k, v) in d) for d in g] for g in got] ==
              [[Dict(k => typeof(v) for (k, v) in d) for d in g] for g in looped]
        @test (length(loop_sent), length(sent), length(read_sent)) == (length(plain), 2, 0)
        @test any(!isempty, looped)
        return got
    end

    # ─────────────────────────────────────────────────────────────────────────
    # The F1 fixture: 20 drivers and their results, two statements instead of 21 (#2045)
    # ─────────────────────────────────────────────────────────────────────────
    @testset "drivers and their results" begin
        drivers() = M.Driver.objects.filter("driverid__@lte" => 20)
        got = check(drivers, :result, "driverid", :resultid)
        @test length(got) == 20
        rows = drivers().order_by("driverid").prefetch_related("result", "driver_standings").list()
        answers, sent = counted(() -> [(r.result.all().count(), r.result.all().exists(), r.driver_standings.all().count()) for r in rows])
        @test isempty(sent)
        @test answers == [(M.Result.objects.filter("driverid" => r.driverid).count(), true,
                           M.Driver_standings.objects.filter("driverid" => r.driverid).count()) for r in rows]
        # A changed query asks the database, on the statement and in its rows.
        wins, sent = counted(() -> rows[1].result.all().filter("positionorder" => 1).count())
        @test length(sent) == 1
        @test wins == M.Result.objects.filter("driverid" => rows[1].driverid, "positionorder" => 1).count()
    end

    # ─────────────────────────────────────────────────────────────────────────
    # More parents than one statement binds on MySQL (4,096 parameters) (#2045)
    # PostgreSQL binds one array and SQLite takes 32,766 values, so both send one second query for 5,000 keys;
    # MySQL sends two.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "5,000 parents" begin
        rows, sent = counted(() -> M.Result.objects.order_by("resultid").limit(5000).values("resultid").
            prefetch_related("test_deletion").list())
        @test length(rows) == 5000
        @test length(sent) == by_engine(pool; postgres = 2, sqlite = 2, mysql = 3)
        @test !rows[end].test_deletion.all().exists()
    end

    # ─────────────────────────────────────────────────────────────────────────
    # Many-to-many: both sides, a self-relation, and a write that drops the loaded rows (#2045)
    # ─────────────────────────────────────────────────────────────────────────
    @testset "many-to-many" begin
        D, Sp, T = M.M2m_driver_endorsement_scratch, M.M2m_sponsor_scratch, M.M2m_teammate_scratch
        clear() = foreach(m -> m.objects.delete(allow_delete_all = true), (D, Sp, T))
        clear()
        try
            sponsors = [Sp.objects.create("name" => n) for n in ("Banco", "Honda", "Unused")]
            senna, prost, nobody = (D.objects.create("driverref" => n) for n in ("senna", "prost", "nobody"))
            senna.sponsors.add(sponsors[1], sponsors[2]); prost.sponsors.add(sponsors[2])
            check(() -> D.objects, :sponsors, "id", :id)
            check(() -> Sp.objects, :drivers, "id", :id)

            mates = [T.objects.create("driverref" => n) for n in ("senna", "prost", "berger")]
            mates[1].teammates.add(mates[2], mates[3]); mates[3].teammates.add(mates[1])
            check(() -> T.objects, :teammates, "id", :id)
            check(() -> T.objects, :teammate_of, "id", :id)

            rows = D.objects.order_by("id").prefetch_related("sponsors").list()
            rows[1].sponsors.remove(sponsors[1])
            names, sent = counted(() -> [s.name for s in rows[1].sponsors.all().list()])
            @test names == ["Honda"] && length(sent) == 1
            @test isempty(counted(() -> rows[2].sponsors.all().list())[2])
        finally
            clear()
        end
    end

    # ─────────────────────────────────────────────────────────────────────────
    # Keys renamed with `db_column` on both sides (#2045, #50)
    # ─────────────────────────────────────────────────────────────────────────
    @testset "db_column keys" begin
        P, C = M.Db_column_pk_scratch, M.Db_column_pk_child_scratch
        clear() = (C.objects.delete(allow_delete_all = true); P.objects.delete(allow_delete_all = true))
        clear()
        try
            a, _ = P.objects.create("label" => "A"), P.objects.create("label" => "B")
            foreach(t -> C.objects.create("tag" => t, "parent" => a.pk), ("a1", "a2"))
            check(() -> P.objects, :pkchildren, "label", :id)
            check(() -> P.objects.values("code", "label"), :pkchildren, "label", :id)
        finally
            clear()
        end
    end

    # ─────────────────────────────────────────────────────────────────────────
    # Text and UUID keys, in the types this engine's driver delivers (#2045)
    # "007" keeps its zeros. `mcl` against `MCL`: MySQL's server default collation (named here, since a database may
    # set another) matches them, so the loop returns that member and so must the second query, which is why it groups
    # by the parent's own spelling; the other engines match neither way. A child whose key is NULL belongs to nobody.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "text and UUID keys" begin
        uuid_type = by_engine(pool; postgres = "UUID", sqlite = "TEXT", mysql = "CHAR(36)")
        code_type = "VARCHAR(20)" * by_engine(pool; postgres = "", sqlite = "", mysql = " COLLATE utf8mb4_0900_ai_ci")
        one, two = string(UUIDs.UUID(1)), string(UUIDs.UUID(2))
        run(sql) = PormG.ConnectionPool.fetch(pool, sql)
        drop_scratch_tables!(pool, _PR_TABLES...)
        try
            run("CREATE TABLE pormg_pr_team (code $code_type PRIMARY KEY, name VARCHAR(40))")
            run("CREATE TABLE pormg_pr_member (id INTEGER PRIMARY KEY, name VARCHAR(40), team $code_type)")
            run("CREATE TABLE pormg_pr_chassis (token $uuid_type PRIMARY KEY, name VARCHAR(40))")
            run("CREATE TABLE pormg_pr_lap (id INTEGER PRIMARY KEY, ms INTEGER, chassis $uuid_type)")
            run("INSERT INTO pormg_pr_team VALUES ('MCL', 'McLaren'), ('007', 'Seven'), ('none', 'Empty')")
            run("INSERT INTO pormg_pr_member VALUES (1, 'Senna', 'MCL'), (2, 'Prost', 'mcl'), (3, 'Mansell', '007'), (4, 'Nobody', NULL)")
            run("INSERT INTO pormg_pr_chassis VALUES ('$one', 'MP4/4'), ('$two', 'FW14')")
            run("INSERT INTO pormg_pr_lap VALUES (1, 81000, '$one'), (2, 82000, '$two'), (3, 80000, '$one'), (4, 1, NULL)")
            PormG.Models.set_models(PrefetchKeys2045, _PR_KEY)
            teams = check(() -> PrefetchKeys2045.Team.objects, :members, "name", :id)
            @test sort(length.(teams)) == by_engine(pool; postgres = [0, 1, 1], sqlite = [0, 1, 1], mysql = [0, 1, 2])
            check(() -> PrefetchKeys2045.Chassis.objects, :laps, "name", :id)
        finally
            drop_scratch_tables!(pool, _PR_TABLES...)
        end
    end

    # ─────────────────────────────────────────────────────────────────────────
    # A query for the related rows: its filter, order and projection, on this engine (#2045)
    # The documented example, compared with the same query run once per driver. The rows are ordered down to a unique
    # column, so the order is compared too. `first()` then reads the loaded row. The window is partitioned by the
    # relation's key, so it numbers each driver's rows as it does alone.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "a query per relation" begin
        drivers() = M.Driver.objects.filter("driverid__@lte" => 20).order_by("driverid")
        numbered = PormG.Functions.RowNumber(over = PormG.Functions.WindowOver(partition_by = "driverid", order_by = ["-points", "resultid"]))
        for own in (() -> M.Result.objects.filter("points__@gt" => 0).values("resultid", "points", "raceid__name").order_by("-points", "resultid"),
                    () -> M.Result.objects.filter("raceid__year__@gte" => 2009).values("points", "raceid__date").order_by("raceid__date", "resultid"),
                    () -> M.Result.objects.values("resultid", "place" => numbered).order_by("resultid"))
            looped = [data(own().filter("driverid" => d.driverid).list()) for d in drivers().list()]
            rows, sent = counted(() -> drivers().prefetch_related("result" => own()).list())
            @test length(sent) == 2
            got, sent = counted(() -> [data(r.result.all().list()) for r in rows])
            @test isempty(sent)
            @test isequal(got, looped)
            firsts, sent = counted(() -> [r.result.all().first() for r in rows])
            @test isempty(sent)
            @test isequal([f === nothing ? nothing : getfield(f, :_data) for f in firsts], [isempty(g) ? nothing : g[1] for g in looped])
        end
    end

    # ─────────────────────────────────────────────────────────────────────────
    # In a transaction, and from tasks (#2045)
    # Both queries run on the block's connection, so they see its uncommitted row. Spawned reads each load their own.
    # ─────────────────────────────────────────────────────────────────────────
    @testset "transactions and tasks" begin
        err = try
            PormG.run_in_transaction(_PR_KEY) do
                sponsor = M.M2m_sponsor_scratch.objects.create("name" => "in the block")
                driver = M.M2m_driver_endorsement_scratch.objects.create("driverref" => "in the block")
                driver.sponsors.add(sponsor)
                row = M.M2m_driver_endorsement_scratch.objects.prefetch_related("sponsors").get("driverref" => "in the block")
                @test [s.name for s in row.sponsors.all().list()] == ["in the block"]
                error("roll back")
            end
        catch e
            e
        end
        @test occursin("roll back", sprint(showerror, err))
        @test !M.M2m_driver_endorsement_scratch.objects.filter("driverref" => "in the block").exists()

        load() = [d.result.all().count() for d in M.Driver.objects.filter("driverid__@lte" => 5).order_by("driverid").prefetch_related("result").list()]
        expected = load()
        @test all(t -> fetch(t) == expected, [Threads.@spawn(load()) for _ in 1:6])
    end
end

StatementCounter.uninstall!()
