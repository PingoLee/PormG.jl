"""
A ForeignKey or OneToOneField takes the type of the field it references (#2081).

A key was an integer whatever it pointed at: to a text column it was created BIGINT, which a server refuses to constrain, and on
SQLite "007" was stored as 7, which joined the rows of "7" and was deleted with them.

    julia --project=test/integration test/unit/test_key_types_2081.jl
"""

using Test
using PormG
using Dates, UUIDs, DataFrames
using PormG.QueryBuilder: F
using PormG: ModelDefinitionError
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
import PormG.Migrations
const Models = PormG.Models   # a `const`, as the other unit files bind it: an import here fails the later ones in a one-process run (#1960)
isdefined(Main, :KeyTypes2081) || include(joinpath(@__DIR__, "helper_key_types_2081.jl"))

struct KtPg <: PormG.PormGPostgres end
struct KtSl <: PormG.PormGSQLite end
struct KtMy <: PormG.PormGMySQL end

# A scratch folder, a SQLite file and its settings under a key of its own.
function kt_scratch(f, name)
  folder = mktempdir(); mkpath(joinpath(folder, "migrations"))
  pool = PormG.ConnectionPool.SQLiteConnectionPool(joinpath(folder, "$name.sqlite"); pool_size = 1)
  settings = PormG.Configuration.Settings(connections = pool, db_def_folder = folder)
  settings.change_db = true; settings.change_data = true
  PormG.config[name] = settings
  try f(pool, settings, folder, name) finally delete!(PormG.config, name); PormG.ConnectionPool.close_pool!(pool) end
end
kt_rows(pool, sql) = [Tuple(r) for r in PormG.ConnectionPool.fetch(pool, sql)]

@testset "a key takes the type of the field it references (#2081)" begin
  # ─────────────────────────────────────────────────────────────────────────────
  # What: text, date and UUID keys, a key to a key and both kinds of link table, from the plan to every read and write on SQLite.
  # Expected SQL: "driver" TEXT(3) … REFERENCES driver ("code"); … WHERE "driver" = ? bound to "007".
  # Why: PormG documents such keys (`pk_field = "licence_no"`), and refused them or matched the wrong rows.
  # ─────────────────────────────────────────────────────────────────────────────
  kt_scratch(KeyTypes2081.run, "key_types_2081")

  # ─────────────────────────────────────────────────────────────────────────────
  # What: the column on each engine, and an integer key as it was: BIGINT, whatever the integer it references.
  # Why: an integer key must plan no migration.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "the column's type" begin
    column(f, conn) = PormG.Dialect._get_column_type(f, conn)
    parent(field) = Models.Model("kt_parent", id = Models.IDField(), ref = field)
    for (field, pg, sl, my) in ((Models.CharField(max_length = 3, unique = true), "VARCHAR(3)", "TEXT(3)", "VARCHAR(3)"), (Models.DateField(unique = true), "DATE", "DATE", "DATE"),
                                (Models.UUIDField(unique = true), "UUID", "TEXT", "CHAR(36)"), (Models.DecimalField(max_digits = 8, decimal_places = 2, unique = true), "DECIMAL(8, 2)", "DECIMAL(8, 2)", "DECIMAL(8,2)"))
      for make in (Models.ForeignKey, Models.OneToOneField)
        key = make(parent(field); pk_field = "ref")
        @test uppercase.((column(key, KtPg()), column(key, KtSl()), column(key, KtMy()))) == (pg, sl, my)
        @test column(key, KtSl()) == column(field, KtSl()) && column(key, KtPg()) == column(field, KtPg())
      end
    end
    for field in (Models.IDField(), Models.IntegerField(unique = true), Models.BigIntegerField(unique = true), Models.PositiveSmallIntegerField(unique = true))
      key = Models.ForeignKey(Models.Model("kt_parent", ref = field); pk_field = "ref")
      @test Models.value_field(key) === key
      @test uppercase(column(key, KtPg())) == "BIGINT" && column(key, KtMy()) == "BIGINT"
    end
    # The target is a name until `set_models`: the key is an integer's until then.
    @test uppercase(column(Models.ForeignKey("Driver"; pk_field = "code"), KtPg())) == "BIGINT"
    # By the parent's column name, as `inspectdb` writes it.
    renamed = Models.Model("kt_parent", id = Models.IDField(), ref = Models.CharField(max_length = 5, unique = true, db_column = "ref_no"))
    @test column(Models.ForeignKey(renamed; pk_field = "ref_no"), KtMy()) == "VARCHAR(5)"
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # What: what set_models refuses: keys that lead back to themselves, a pk_field that names nothing, a default the column cannot hold.
  # Why: such a key has no type, and each was accepted and failed later, or never.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "a key with no answer is refused where it is declared" begin
    register(text) = try KeyTypes2081.load_models("module models\nimport PormG.Models\n$text\nend", "key_types_refused"); nothing catch e; e end
    kt_scratch("key_types_refused") do _, _, _, _
      message(e) = (@test e isa ModelDefinitionError; replace(sprint(showerror, e), r"\e\[[0-9;]*m" => ""))
      cycle = register("""A = Models.Model("kt_a", b = Models.OneToOneField("B", primary_key = true))
        B = Models.Model("kt_b", a = Models.OneToOneField("A", primary_key = true))\nModels.@models A B""")
      @test occursin("leads back to itself", message(cycle))
      itself = register("""A = Models.Model("kt_a", id = Models.IDField(), up = Models.ForeignKey("A", pk_field = "up"))\nModels.@models A""")
      @test occursin("leads back to itself", message(itself))
      unknown = register("""A = Models.Model("kt_a", id = Models.IDField())\nB = Models.Model("kt_b", id = Models.IDField(), a = Models.ForeignKey("A", pk_field = "code"))\nModels.@models A B""")
      @test occursin("has no such field or column", message(unknown)) && occursin("id", message(unknown))
      parent = """A = Models.Model("kt_a", id = Models.IDField(), day = Models.DateField(unique = true), code = Models.CharField(max_length = 3, unique = true), fee = Models.DecimalField(max_digits = 6, decimal_places = 2, unique = true))\n"""
      for (pk, default) in (("day", "\"soon\""), ("id", "\"SEN\""), ("code", "\"SENNA\""), ("fee", "\"1.234\""))
        e = register(parent * """B = Models.Model("kt_b", id = Models.IDField(), a = Models.ForeignKey("A", pk_field = "$pk", default = $default))\nModels.@models A B""")
        @test occursin("has a default", message(e))
      end
      # An integer key's default takes the spellings an integer field's does (#614, #780), and is that integer.
      int_key(kind, default) = parent * """B = Models.Model("kt_b", id = Models.IDField(), a = Models.$kind("A", default = $default))\nModels.@models A B"""
      for kind in ("ForeignKey", "OneToOneField")
        for default in ("\"0x10\"", "\"0b10\"", "\"0o10\"", "\"+ 1\"", "\"12.5\"", "\"not a number\"", "5.0", "3.5")
          @test occursin("has a default", message(register(int_key(kind, default))))
        end
        for default in ("16", "\"16\"", "\" 16 \"", "\"+16\"", "\"00016\"")
          M = KeyTypes2081.load_models("module models\nimport PormG.Models\n$(int_key(kind, default))\nend", "key_types_refused")
          @test Base.invokelatest(() -> M.B.fields["a"].default) === Int64(16)
        end
      end
      @test Models.ForeignKey("A", default = "5").default === Int64(5) && Models.ForeignKey("A", default = "007").default == "007"
      good = parent * """B = Models.Model("kt_b", id = Models.IDField(), day = Models.ForeignKey("A", pk_field = "day", default = "1988-05-15", related_name = "b1"),
        code = Models.ForeignKey("A", pk_field = "code", default = "007", related_name = "b2"), a = Models.ForeignKey("A", default = "7", related_name = "b3"))\nModels.@models A B"""
      @test register(good) === nothing
      # A chain of any length that ends somewhere is no cycle, and a model may reference itself.
      @test register("""A = Models.Model("kt_a", code = Models.CharField(max_length = 3, primary_key = true), boss = Models.ForeignKey("A", null = true))\nModels.@models A""") === nothing
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # What: a text key whose column compares without case (SQLite's `NOCASE`; MySQL's default collation), and a child spelled `mcl` under `MCL`.
  # Expected: `prefetch_related` gives the rows the accessor gives, both of them; its second query reads `"Tb_1"."code"`, the parent's column.
  # Why: the groups are keyed by the parent's spelling. Read off the child's own column, `mcl` belonged to no group and the read raised.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "prefetch_related groups by the parent's spelling of the key" begin
    kt_scratch("key_types_nocase") do pool, settings, folder, key
      foreach(s -> PormG.ConnectionPool.fetch(pool, s), ("CREATE TABLE kt_nc_team (code TEXT COLLATE NOCASE PRIMARY KEY)",
        "CREATE TABLE kt_nc_member (id INTEGER PRIMARY KEY, team TEXT COLLATE NOCASE)", "INSERT INTO kt_nc_team VALUES ('MCL'), ('007')",
        "INSERT INTO kt_nc_member VALUES (1, 'MCL'), (2, 'mcl'), (3, '007')"))
      M = KeyTypes2081.load_models("""module models\nimport PormG.Models
        Team = Models.Model("kt_nc_team", code = Models.CharField(max_length = 3, primary_key = true))
        Member = Models.Model("kt_nc_member", id = Models.IDField(), team = Models.ForeignKey("Team", related_name = "members"))
        Models.@models Team Member\nend""", key)
      Base.invokelatest() do
        ids(team) = sort([m.id for m in team.members.all().list()])
        @test [ids(t) for t in M.Team.objects.order_by("code").list()] == [[3], [1, 2]]
        @test [ids(t) for t in M.Team.objects.order_by("code").prefetch_related("members").list()] == [[3], [1, 2]]
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # What: a key beside a plain field of the same type, over types PormG treats by their struct: a duration, a decimal, a timestamp.
  # Expected SQL: the same for both, with the column's name changed.
  # Why: each place that asked "is this a DurationField?" of the key itself got no. On SQLite 100 hours sorted before 90, and on
  #   MySQL "01:30:00" was compared with a number of microseconds.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "a key behaves as a plain field of its type" begin
    text = """module models\nimport PormG.Models
      Stint = Models.Model("pormg_kt_stint", id = Models.IDField(), lasted = Models.DurationField(unique = true), cost = Models.DecimalField(max_digits = 6, decimal_places = 2, unique = true), at = Models.DateTimeField(unique = true))
      Lap = Models.Model("pormg_kt_lap", id = Models.IDField(), n = Models.IntegerField(), k = Models.ForeignKey("Stint", pk_field = "lasted", null = true, related_name = "by_k"), v = Models.DurationField(null = true),
        dk = Models.ForeignKey("Stint", pk_field = "cost", null = true, related_name = "by_dk"), dv = Models.DecimalField(max_digits = 6, decimal_places = 2, null = true),
        tk = Models.ForeignKey("Stint", pk_field = "at", null = true, related_name = "by_tk", db_constraint = false), tv = Models.DateTimeField(null = true))
      Models.@models Stint Lap\nend\n"""
    kt_scratch("key_types_plain") do pool, settings, folder, key
      KeyTypes2081.plan(pool, settings, folder, text); KeyTypes2081.apply(pool, settings)
      @test KeyTypes2081.plan(pool, settings, folder, text) == ""
      M = KeyTypes2081.load_models(text, key)
      Base.invokelatest() do
        hours = (9, 90, 100)
        for (i, h) in enumerate(hours)
          M.Stint.objects.create("lasted" => Hour(h), "cost" => i + 0.25, "at" => DateTime(1950, 5, i))
          M.Lap.objects.create("n" => h, "k" => Hour(h), "v" => Hour(h), "dk" => i + 0.25, "dv" => i + 0.25, "tk" => DateTime(1950, 5, i), "tv" => DateTime(1950, 5, i))
        end
        laps(q) = [r.n for r in q.order_by("n").list()]
        for (lookup, value, want) in (("__@gt", Hour(90), [100]), ("__@gte", Hour(90), [90, 100]), ("__@lt", Hour(90), [9]), ("__@range", [Hour(80), Hour(200)], [90, 100]), ("", Hour(90), [90]), ("__@in", [Hour(9), Hour(100)], [9, 100]))
          @test laps(M.Lap.objects.filter("k$lookup" => value)) == laps(M.Lap.objects.filter("v$lookup" => value)) == want
        end
        @test [r.n for r in M.Stint.objects.get("lasted" => Hour(100)).by_k.all().list()] == [100]
        refused(f) = try f(); nothing catch e; typeof(e) end
        for column in ("dk", "dv")
          @test refused(() -> M.Lap.objects.filter("n" => 9).update(column => F("n") / 3.0)) === PormG.QueryBuildError
          @test refused(() -> M.Lap.objects.filter("n" => 9).update(column => F("n") * 1000000)) !== nothing
        end
        @test M.Lap.objects.get("n" => 9).dk == M.Lap.objects.get("n" => 9).dv
        fields = M.Lap.fields
        QB = PormG.QueryBuilder
        for (k, v) in (("k", "v"), ("tk", "tv"))
          @test QB._bulk_source_cell(KtMy(), fields[k], "1950-05-13T14:00:00.000+00:00") == QB._bulk_source_cell(KtMy(), fields[v], "1950-05-13T14:00:00.000+00:00")
        end
        # A time the server would round is refused by COPY as by every other write.
        @test refused(() -> QB._copy_value(fields["k"], Nanosecond(1500))) === refused(() -> QB._copy_value(fields["v"], Nanosecond(1500))) !== nothing
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # What: a key's default in the DDL, beside a plain field's with the same declaration.
  # Expected SQL: … DEFAULT '14:30:00' for `default = "14:30"`, on both.
  # Why: the text went in as it was written. A new column filled the old rows with a value no parent holds, and the next plan was empty.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "a default has the form of the referenced field" begin
    for (make, texts) in ((Models.TimeField, ("14:30", "14:30:00.500")), (Models.DurationField, ("1:30:00", "1:27.452")), (Models.DateTimeField, ("1950-05-13T14:00:00", "1950-05-13T14:00:00Z")),
                          (Models.DateField, ("1988-05-15",)), (Models.FloatField, ("1.50",))), text in texts, conn in (KtPg(), KtSl(), KtMy())
      key = Models.ForeignKey(Models.Model("kt_parent", id = Models.IDField(), ref = make(unique = true)); pk_field = "ref", default = text, null = true)
      default(field) = match(r"DEFAULT (\S+)", PormG.Dialect.field_to_column("c", field, conn))[1]
      @test default(key) == default(make(default = text, null = true))
    end
    for (make, text) in ((Models.GenericIPAddressField, "2001:DB8::1"), (Models.CIDRField, "2001:DB8::/32"))
      key = Models.ForeignKey(Models.Model("kt_parent", id = Models.IDField(), ref = make(unique = true)); pk_field = "ref", default = text, null = true)
      @test Migrations._column_default(key, KtPg()) == Migrations._column_default(make(default = text, null = true), KtPg())
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # What: a `pk_field` in another letter case, as `inspectdb` writes the constraint `REFERENCES driver(driverid)` over `driverId`.
  # Why: SQLite and MySQL take any case. Such a model worked, and its key to an integer must not be refused now.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "a pk_field that differs in case only" begin
    parent = Models.Model("kt_parent", driverId = Models.IDField(), code = Models.CharField(max_length = 3, unique = true))
    @test Models.referenced_field_name(parent, "driverid") == "driverId" && Models.referenced_field_name(parent, "driver") === nothing
    @test PormG.Dialect._get_column_type(Models.ForeignKey(parent; pk_field = "CODE"), KtMy()) == "VARCHAR(3)"
    # Registered, it takes the field's own spelling, which PostgreSQL quotes, and the column of a renamed field.
    kt_scratch("key_types_case") do _, _, _, key
      M = KeyTypes2081.load_models("""module models\nimport PormG.Models
        Driver = Models.Model("pormg_kt_case", driverId = Models.IDField(), code = Models.CharField(max_length = 3, unique = true, db_column = "r_col"))
        Lap = Models.Model("pormg_kt_case_lap", id = Models.IDField(), a = Models.ForeignKey("Driver", pk_field = "driverid", related_name = "a"), b = Models.ForeignKey("Driver", pk_field = "CODE", related_name = "b"))
        Models.@models Driver Lap\nend""", key)
      @test Base.invokelatest(() -> (M.Lap.fields["a"].pk_field, Models.fk_target_column(M.Lap.fields["b"]))) == ("driverId", "r_col")
      @test Base.invokelatest(() -> occursin("\"Tb_1\".\"r_col\"", M.Lap.objects.values("b__driverId").list(show_query = :sql)))
      @test Base.invokelatest(() -> occursin("\"Tb\".\"r_col\" = \"Tb_1\".\"b\"", M.Driver.objects.values("b__id").list(show_query = :sql)))   # and from the other side
    end
    # A declared link table takes it too, whichever model is registered first.
    for order in ("Tag Driver Link", "Link Tag Driver")
      kt_scratch("key_types_case_link") do pool, settings, folder, key
        text = """module models\nimport PormG.Models
          Tag = Models.Model("pormg_kt_case_tag", id = Models.IDField(), name = Models.CharField(max_length = 9))
          Driver = Models.Model("pormg_kt_case_driver", driverId = Models.IDField(), name = Models.CharField(max_length = 9), tags = Models.ManyToManyField("Tag", through = "Link", source_field = "d", target_field = "t", related_name = "drivers"))
          Link = Models.Model("pormg_kt_case_link", id = Models.IDField(), d = Models.ForeignKey("Driver", pk_field = "driverid", related_name = "+"), t = Models.ForeignKey("Tag", pk_field = "ID", related_name = "+"))
          Models.@models $order\nend"""
        KeyTypes2081.plan(pool, settings, folder, text); KeyTypes2081.apply(pool, settings)
        M = KeyTypes2081.load_models(text, key)
        Base.invokelatest() do
          tag, driver = M.Tag.objects.create("name" => "wet"), M.Driver.objects.create("name" => "Senna")
          driver.tags.add(tag)
          @test M.Driver.objects.values("tags__id").list()[1].tags__id == tag.id
        end
      end
    end
    # A database whose constraint is written so: `inspectdb` and the next plan change nothing, for an integer key and a text one.
    kt_scratch("key_types_case_live") do pool, settings, folder, key
      foreach(s -> PormG.ConnectionPool.fetch(pool, s), ("CREATE TABLE dr (driverId INTEGER PRIMARY KEY AUTOINCREMENT, Code TEXT(3) NOT NULL UNIQUE)",
        "CREATE TABLE lap (id INTEGER PRIMARY KEY AUTOINCREMENT, a INTEGER NULL REFERENCES dr(driverid) ON DELETE CASCADE, b TEXT(3) NULL REFERENCES dr(CODE) ON DELETE CASCADE)"))
      KeyTypes2081.quiet(() -> Migrations.import_models_from_sqlite(key; force_replace = true, file = "models.jl"))
      text = KeyTypes2081.plan(pool, settings, folder, read(joinpath(folder, "models.jl"), String))
      @test !occursin("REFERENCES", text) && !occursin("pormg-lossy-alter", text)
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # What: a SQLite table PormG made before: the plan changes the key's type and keeps every row, and the rows whose zeros SQLite
  #   dropped are counted first and stop the plan when no parent holds what is left.
  # Expected SQL: the twelve-step rebuild, INSERT INTO new (…) SELECT … FROM old.
  # Why: 7 came from "007" or from "7", and no migration can tell. It must not fail half way, or lose a row.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "a table made before, on SQLite" begin
    declared = """module models\nimport PormG.Models
      Driver = Models.Model("pormg_kt_old_driver", id = Models.IDField(), code = Models.CharField(max_length = 3, unique = true))
      Result = Models.Model("pormg_kt_old_result", id = Models.IDField(), points = Models.IntegerField(), driver = Models.ForeignKey("Driver", pk_field = "code", on_delete = "CASCADE"))
      Models.@models Driver Result\nend\n"""
    for (orphan, constraint) in ((false, true), (true, true), (true, false), (false, false))
      models = constraint ? declared : replace(declared, "pk_field = \"code\"" => "pk_field = \"code\", db_constraint = false")
      kt_scratch("key_types_old_$(orphan)_$constraint") do pool, settings, folder, key
        sql(s) = PormG.ConnectionPool.fetch(pool, s)
        # The models with an integer key, then the column pointed at `code`, as 0.14.0 created it.
        KeyTypes2081.plan(pool, settings, folder, models); KeyTypes2081.apply(pool, settings)
        text = only(kt_rows(pool, "SELECT sql FROM sqlite_master WHERE name = 'pormg_kt_old_result'"))[1]
        sql("DROP TABLE pormg_kt_old_result"); sql(replace(text, "\"driver\" TEXT(3)" => "\"driver\" INTEGER"))
        foreach(sql, ("INSERT INTO pormg_kt_old_driver (id, code) VALUES (1, 'SEN'), (2, '007')", "INSERT INTO pormg_kt_old_result (id, points, driver) VALUES (10, 9, 'SEN')"))
        orphan || sql("INSERT INTO pormg_kt_old_driver (id, code) VALUES (3, '7')")
        # Without a constraint a row may point at nothing. It joined nothing and will join nothing, so it stops no plan.
        constraint || sql("INSERT INTO pormg_kt_old_result (id, points, driver) VALUES (9, 1, 0)")
        dangling = constraint ? [] : [("integer",)]
        sql("PRAGMA foreign_keys = OFF"); sql("INSERT INTO pormg_kt_old_result (id, points, driver) VALUES (11, 6, '007')")
        @test kt_rows(pool, "SELECT typeof(driver) FROM pormg_kt_old_result ORDER BY id") == [dangling; ("text",); ("integer",)]
        @test occursin("driver", KeyTypes2081.plan(pool, settings, folder, models))
        if orphan
          e = try KeyTypes2081.apply(pool, settings); nothing catch e; e end
          @test e isa PormG.MigrationPrecheckError && occursin("1 row(s) would fail", sprint(showerror, e)) && occursin("pormg_kt_old_driver", sprint(showerror, e))
          @test kt_rows(pool, "SELECT typeof(driver) FROM pormg_kt_old_result ORDER BY id") == [dangling; ("text",); ("integer",)]   # nothing ran
        else
          KeyTypes2081.apply(pool, settings)
          @test kt_rows(pool, "SELECT id, points, driver, typeof(driver) FROM pormg_kt_old_result ORDER BY id") == [constraint ? [] : [(9, 1, "0", "text")]; (10, 9, "SEN", "text"); (11, 6, "7", "text")]
          @test KeyTypes2081.plan(pool, settings, folder, models) == ""
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # What: inspectdb reads the keys back, and its models plan nothing.
  # Why: a key read back as an integer would be changed by the next plan.
  # ─────────────────────────────────────────────────────────────────────────────
  @testset "inspectdb" begin
    kt_scratch("key_types_inspect") do pool, settings, folder, key
      KeyTypes2081.plan(pool, settings, folder, KeyTypes2081.MODELS); KeyTypes2081.apply(pool, settings)
      KeyTypes2081.quiet(() -> Migrations.import_models_from_sqlite(key; force_replace = true, file = "models.jl"))
      generated = read(joinpath(folder, "models.jl"), String)
      @test occursin("pk_field=\"code\"", replace(generated, " = " => "=")) && occursin("pk_field=\"day\"", replace(generated, " = " => "="))
      @test KeyTypes2081.plan(pool, settings, folder, generated) == ""
    end
  end
end
