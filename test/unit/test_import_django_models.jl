using Test
using Logging
using PormG
using PormG.Migrations
import PormG.Models
# #768's round-trip applies the translated CHECKs to a real SQLite table.
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
import PormG.ConnectionPool: SQLiteConnectionPool, close_pool!

function import_fixture_to_temp(fixture; output_file = "django_models_from_txt_unit.jl", force_replace = true)
    config_key, db_dir_existed = temp_import_config!()

    import_models_from_django(
        fixture;
        db = config_key,
        file = output_file,
        force_replace = force_replace,
    )

    return config_key, db_dir_existed, joinpath(config_key, output_file)
end

"""
    temp_import_config!(; django_prefix = nothing)

Register a throwaway config keyed on a fresh temp directory. `django_prefix` defaults to `nothing`
(the unprefixed case every pre-#345 testset in this file relies on); pass an app label to exercise
the prefixed path, where the prefix lands in `db_table` rather than in the positional model name.
"""
function temp_import_config!(; django_prefix::Union{Nothing, String} = nothing)
    config_key = mktempdir()
    db_dir_existed = isdir(PormG.MODEL_PATH)

    PormG.config[config_key] = PormG.Configuration.Settings(
        db_def_folder = config_key,
        django_prefix = django_prefix,
    )

    return config_key, db_dir_existed
end

"""
    import_django_source(source; django_prefix = nothing, output_file = ...)

Import `source` under a throwaway config and return `(generated_text, config_key, db_dir_existed)`.
Callers must `cleanup_import_test!(config_key, db_dir_existed)` in a `finally`.
"""
function import_django_source(source::String;
                              django_prefix::Union{Nothing, String} = nothing,
                              output_file::String = "django_345_unit.jl")
    config_key, db_dir_existed = temp_import_config!(django_prefix = django_prefix)
    import_models_from_django(source; db = config_key, file = output_file, force_replace = true)
    return read(joinpath(config_key, output_file), String), config_key, db_dir_existed
end

function cleanup_import_test!(config_key, db_dir_existed)
    delete!(PormG.config, config_key)

    isdir(config_key) && rm(config_key; recursive = true)

    if !db_dir_existed && isdir(PormG.MODEL_PATH) && isempty(readdir(PormG.MODEL_PATH))
        rm(PormG.MODEL_PATH)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: txt file input generates PormG model definitions
# This verifies that import_models_from_django accepts a path to Django model
# text and writes Julia model declarations without requiring a live database.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reads model definitions from txt path" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_from_txt.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(fixture)

    try
        @test isfile(generated_path)

        generated_text = read(generated_path, String)
        # #1650, #1672: the importer binds every model with a typed global
        # (`Race::Models.ModelType = …`); the expectations below name models, so they read the text
        # with the annotation taken off.
        @test occursin(r"\n[A-Za-z_][A-Za-z0-9_]*::Models\.ModelType = Models\.Model\(", generated_text)
        @test !occursin(r"(?m)^(const )?[A-Za-z_][A-Za-z0-9_]* = Models\.Model\(", generated_text)
        generated = replace(generated_text, "::Models.ModelType = Models.Model(" => " = Models.Model(")
        @test occursin("module django_models_from_txt_unit", generated)
        @test occursin("\nRace_venue = Models.Model(", generated)
        @test occursin("server_id = Models.ForeignKey(\"Timing_server\"", generated)
        @test occursin("on_delete=RESTRICT", generated)
        @test occursin("host_gp_id = Models.ForeignKey(\"Grand_PRIX\"", generated)
        @test occursin("on_delete=SET_NULL", generated)
        @test occursin("medical_def = Models.JSONField(blank=true, null=true)", generated)
        @test occursin("\nTeamPrincipal = Models.Model(", generated)
        @test occursin("password = Models.CharField()", generated)
        @test occursin("\nLoginToken = Models.Model(", generated)
        @test occursin("created_at = Models.DateTimeField(auto_now_add=true)", generated)
        @test occursin("\nIssueReport = Models.Model(", generated)
        @test occursin("image = Models.ImageField(blank=true, null=true, editable=true)", generated)
        @test occursin("reply = Models.TextField(blank=true, default=\"\")", generated)
        @test occursin("reply_by_id = Models.ForeignKey(\"TeamPrincipal\"", generated)
        @test occursin("related_name=\"reports_answered\"", generated)
        @test occursin("user_read_at = Models.DateTimeField(blank=true, null=true)", generated)
        @test occursin("\nPit_crewHQ = Models.Model(", generated)
        # `id` is emitted as `id`, not `_id` (#317): it was only ever prefixed because PormG's
        # `reserved_words` list wrongly carried it — it is an ordinary Julia identifier.
        #
        # The DECLARED `id = models.AutoField(primary_key=True)` on `Pit_crewHQ` now renders as
        # `IDField` (#399), which every synthetic `id` in this file also renders as — so the
        # rendered line alone no longer pins the name to THIS class. The marker does: it names the
        # class and the field, and it is emitted only for the declaration, never for a synthetic id.
        @test occursin("field 'id' on 'Pit_crewHQ' is a Django AutoField (INTEGER)", generated)
        @test occursin("id = Models.IDField()", generated)
        @test !occursin("_id = Models.IDField()", generated)
        @test occursin("user_id = Models.OneToOneField(\"TeamPrincipal\"", generated)
        @test occursin("created_on = Models.DateTimeField(auto_now=true)", generated)
        @test !occursin("objects = Models.Manager", generated)
        @test occursin("\nLap_telemetry = Models.Model(", generated)
        @test occursin("weight_kg = Models.FloatField(null=true)", generated)
        @test occursin("slot_time = Models.TimeField(null=true)", generated)
        @test occursin("service_time = Models.DurationField(null=true)", generated)
        @test occursin("\nGrand_prix_group = Models.Model(", generated)
        @test occursin("authored_by_id = Models.ForeignKey(\"TeamPrincipal\"", generated)
        @test occursin("gps = Models.ManyToManyField(\"Grand_PRIX\", related_name=\"gp_groups\")", generated)
        @test !occursin("gps_id", generated)
        @test occursin("\nMedia_programme = Models.Model(", generated)
        @test occursin("target_tier = Models.PositiveSmallIntegerField(default=3)", generated)
        @test occursin("allowed_kinds = Models.JSONField(blank=true, default=\"[]\")", generated)
        @test occursin("created_at = Models.DateTimeField(auto_now_add=true)", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: invalid content returns without generating a model file
# This covers text files that are not Django model definitions, keeping the
# importer non-destructive when users pass the wrong file or pasted content.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer ignores invalid non-model content" begin
    config_key, db_dir_existed = temp_import_config!()
    output_file = "invalid_django_models_unit.jl"
    generated_path = joinpath(config_key, output_file)

    try
        import_models_from_django(
            "this is not a Django models.py file";
            db = config_key,
            file = output_file,
            force_replace = true,
        )

        @test !isfile(generated_path)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: unsupported model base classes are ignored
# This verifies helper/proxy classes do not get converted while valid
# models.Model classes in the same file still generate PormG models.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer skips unsupported model base classes" begin
    django_text = """
from django.db import models

class PlainHelper(object):
    name = models.CharField(max_length=50)

class ProxyUser(TeamPrincipal):
    pass

class SupportedThing(models.Model):
    label = models.CharField(max_length=50)
"""
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        django_text;
        output_file = "unsupported_base_classes_unit.jl",
    )

    try
        generated = read(generated_path, String)
        @test occursin("\nSupportedThing::Models.ModelType = Models.Model(", generated)
        @test occursin("label = Models.CharField(max_length=50)", generated)
        # `PlainHelper(object)` is a helper by its base list, so it leaves no trace at all.
        @test !occursin("PlainHelper", generated)
        # `ProxyUser(TeamPrincipal)` is NOT the same case, and used to be treated as though it were.
        # Its only base is unresolvable and its body is `pass`, so every column it might have lives
        # somewhere the importer cannot see — which is equally the shape of a real model and of a
        # helper. It is still not emitted as a table, but dropping it in silence is how a genuine
        # model disappears without a trace, so it now says so (#370).
        @test !occursin(r"(const )?ProxyUser(::Models\.ModelType)? = Models\.Model", generated)
        @test occursin("# PormG: class 'ProxyUser' inherits 'TeamPrincipal'", generated)
        @test occursin("declares no field of its own", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: an unsupported field type costs its column, not the file (#410)
#
# This testset used to lock the OPPOSITE contract — "unsupported field types fail with field
# context" — and #410 retired it deliberately. The failure context was never the problem; the blast
# radius was. `getfield(Models, :ArrayField)` raised out of `_import_django_apps`, so one column PormG
# cannot represent cost every model in every app of the call, and #268, #342 and #399 each closed that
# for one specific cause before the next unmapped type walked back into it.
#
# Run through the SINGLE-APP arity on purpose: the multi-app coverage lives in
# `test_import_django_project.jl`, and `strict_fields` has to reach both entry points.
#
# The fixture used `models.ArrayField(null=True)` until #943 taught the importer to read ArrayField;
# `FilePathField` is a type PormG has no field for, and the project file's #410 example already.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reports and skips unsupported field types (#410)" begin
    django_text = """
from django.db import models

class UnsupportedFieldModel(models.Model):
    tags = models.FilePathField(null=True)
    label = models.CharField(max_length=50)
"""
    config_key, db_dir_existed = temp_import_config!()

    try
        import_models_from_django(
            django_text;
            db = config_key,
            file = "unsupported_field_unit.jl",
            force_replace = true,
        )
        generated = read(joinpath(config_key, "unsupported_field_unit.jl"), String)

        # The model is emitted, and the readable column with it — the assertion the old contract
        # could not make, because nothing was emitted at all.
        @test occursin("UnsupportedFieldModel::Models.ModelType = Models.Model(", generated)
        @test occursin("label = Models.CharField(max_length=50)", generated)
        # The unreadable one is gone...
        @test !occursin("tags = Models.", generated)
        # ...and reported with the same three facts the old exception carried: the field, the class
        # and the type. Plus the models.py line, which the exception never gave.
        @test occursin("# PormG: field 'tags' on 'UnsupportedFieldModel' (models.py line 4) is a " *
                       "models.FilePathField, a field type PormG does not implement — NOT imported",
                       generated)
        @test occursin("NOT imported", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end

    # `strict_fields = true` restores the raise for a caller who would rather fail than receive a
    # model with a column missing — through the single-app arity, which threads the keyword
    # independently of the pairs one.
    config_key2, db_dir_existed2 = temp_import_config!()
    try
        # #268 audit: importer failures are typed. The old `UndefVarError` wrapped as an
        # `InvalidMigrationError`; the guard raises one of its own, so the type is unchanged.
        err = @test_throws PormG.InvalidMigrationError import_models_from_django(
            django_text;
            db = config_key2,
            file = "unsupported_field_strict_unit.jl",
            force_replace = true,
            strict_fields = true,
        )

        message = sprint(showerror, err.value)
        @test occursin("tags", message)
        @test occursin("UnsupportedFieldModel", message)
        @test occursin("models.FilePathField", message)
        @test occursin("strict_fields = true", message)
        # The ArrayField-only caveat about `autofields_ignore` stays out of every other type's message.
        @test !occursin("drops EVERY ArrayField", message)
    finally
        cleanup_import_test!(config_key2, db_dir_existed2)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#943): an ArrayField is read through its element, in every spelling
#
# `ArrayField` takes its element as a positional FIELD CALL, which `parse_field_args` (keywords only)
# could not read, so #28 left it on #410's report-and-skip path. Now the element is split off, mapped
# like any other field, and the column is built — and the generated file has to load, because a
# column that renders but does not evaluate is the abort #410 exists to prevent, moved one step later.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reads ArrayField(models.X(...)) into Models.ArrayField (#943)" begin
    source = """
from django.db import models
from django.contrib.postgres import fields
from django.contrib.postgres.fields import ArrayField

class Race_strategy(models.Model):
    tyre_compounds = ArrayField(models.CharField(max_length=10), size=8)
    pit_laps = models.ArrayField(models.IntegerField(), default=list, blank=True)
    lap_deltas = fields.ArrayField(
        models.DecimalField(max_digits=7, decimal_places=3),
        null=True,
    )
    flags = ArrayField(base_field=models.BooleanField(null=True))
    sectors = ArrayField(models.CharField(max_length=3, db_index=True))
    stint_laps = ArrayField(models.IntegerField(), 20)
    compounds = ArrayField(models.CharField(max_length=4), **ARRAY_OPTS)
"""
    generated, config_key, db_dir_existed = import_django_source(source;
                                                                 output_file = "arrayfield_943_unit.jl")
    try
        # The issue's acceptance line, in the renderer's own spelling (`test_array_field.jl`). This
        # is the bare-name import, which used to take the "field-shaped call" warning path.
        @test occursin("tyre_compounds = Models.ArrayField(Models.CharField(max_length=10), size=8)",
                       generated)
        # `models.ArrayField(...)`, and Django's `default=list` — a callable, not a literal — as the
        # empty-array default. It used to reach the constructor as the text "[]".
        @test occursin("pit_laps = Models.ArrayField(Models.IntegerField(), blank=true, default=\"{}\")",
                       generated)
        # Through a module alias, wrapped across lines; the element keeps its type modifiers.
        @test occursin("lap_deltas = Models.ArrayField(Models.DecimalField(max_digits=7, " *
                       "decimal_places=3), null=true)", generated)
        # The `base_field=` keyword spelling, and an element-level `null` — the element-NULL rule,
        # which is not the column's.
        @test occursin("flags = Models.ArrayField(Models.BooleanField(null=true))", generated)

        # A column option on the ELEMENT. Django ignores it there; PormG refuses it, so passing it
        # through would have failed the whole column. Dropped, and the file says so.
        @test occursin("sectors = Models.ArrayField(Models.CharField(max_length=3))", generated)
        @test occursin("# PormG: field 'sectors' on 'Race_strategy' is an ArrayField whose CharField " *
                       "element declares `db_index`", generated)

        # Django's `size` is the signature's SECOND positional slot. Left positional, it was dropped
        # with no report — and PormG enforces `size` on every write.
        @test occursin("stint_laps = Models.ArrayField(Models.IntegerField(), size=20)", generated)
        # ...but a `**kwargs` in that slot is not one, and must not be read as `size` — that aborted
        # the whole import. It is passed over, as on any other field.
        @test occursin("compounds = Models.ArrayField(Models.CharField(max_length=4))", generated)

        # Nothing was skipped: no #410 report and no "cannot read" report survives.
        @test !occursin("NOT imported", generated)

        # The file evaluates, and each column is a real array of the declared element.
        sandbox = Module()
        Core.eval(sandbox, Meta.parse(generated))
        strategy = Core.eval(sandbox, :(arrayfield_943_unit.Race_strategy))
        tyres = strategy.fields["tyre_compounds"]
        @test tyres isa PormG.Models.sArrayField
        @test tyres.base_field isa PormG.Models.sCharField
        @test tyres.base_field.max_length == 10
        @test tyres.size == 8
        @test strategy.fields["pit_laps"].default == "{}"
        @test strategy.fields["lap_deltas"].base_field.decimal_places == 3
        @test strategy.fields["flags"].base_field.null
        @test strategy.fields["stint_laps"].size == 20
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end

    # The model gate reads the same recognition. A class whose base the import cannot resolve is a
    # model only if its own body declares a column, and `fields.ArrayField(...)` now counts as one —
    # it used to be judged by namespace alone, and `fields` is not `models`. The control: a class
    # whose only member is an unreadable `fields.HStoreField()` is still not taken for a model.
    gated, key5, existed5 = import_django_source("""
from django.db import models
from django.contrib.postgres import fields

class Lap_log(TimeStampedModel):
    sectors = fields.ArrayField(models.IntegerField())

class Lap_note(TimeStampedModel):
    sectors = fields.HStoreField()
"""; output_file = "arrayfield_943_gate.jl")
    try
        @test occursin("Lap_log::Models.ModelType = Models.Model(", gated)
        @test occursin("sectors = Models.ArrayField(Models.IntegerField())", gated)
        @test !occursin(r"(const )?Lap_note(::Models\.ModelType)? = Models\.Model\(", gated)
    finally
        cleanup_import_test!(key5, existed5)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#1021): a SearchVectorField is read in its bare spelling too
#
# Django ships it in `django.contrib.postgres.search`, so the idiomatic declaration is a bare
# `SearchVectorField(...)` that `_FIELD_CALL_RE` never matched — the #943 widening, for a second name.
# `models.SearchVectorField(...)` resolves by name now that the constructor exists. The file loads.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reads SearchVectorField into Models.SearchVectorField (#1021)" begin
    source = """
from django.db import models
from django.contrib.postgres.search import SearchVectorField
from django.contrib.postgres import search

class Race_report(models.Model):
    title = models.CharField(max_length=200)
    search = SearchVectorField(null=True)
    summary_search = search.SearchVectorField(null=True, blank=True)
"""
    generated, config_key, db_dir_existed = import_django_source(source;
                                                                 output_file = "searchvector_1021_unit.jl")
    try
        @test occursin("search = Models.SearchVectorField(null=true)", generated)
        @test occursin("summary_search = Models.SearchVectorField(blank=true, null=true)", generated)
        @test !occursin("NOT imported", generated)
        sandbox = Module()
        Core.eval(sandbox, Meta.parse(generated))
        report = Core.eval(sandbox, :(searchvector_1021_unit.Race_report))
        @test report.fields["search"] isa PormG.Models.sSearchVectorField
        @test report.fields["summary_search"].blank
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#943): an element PormG's ArrayField cannot hold stays reported, by name
#
# Reading the element is what lets the report name it. "a field type PormG does not implement" is
# false of `ArrayField` itself, so the marker and the `strict_fields` error both say which element
# was refused — and a supported element must not trip `strict_fields` at all.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reports an ArrayField element it cannot hold (#943)" begin
    unholdable = """
from django.db import models
from django.contrib.postgres.fields import ArrayField

class Telemetry(models.Model):
    label = models.CharField(max_length=20)
    payloads = ArrayField(models.JSONField())
    grid = ArrayField(ArrayField(models.IntegerField()))
    loose = models.ArrayField(null=True)
"""
    generated, config_key, db_dir_existed = import_django_source(unholdable;
                                                                 output_file = "arrayfield_943_bad.jl")
    try
        # The model and its readable column survive; none of the three arrays do.
        @test occursin("label = Models.CharField(max_length=20)", generated)
        @test !occursin("payloads = Models.", generated)
        @test !occursin("grid = Models.", generated)
        @test !occursin("loose = Models.", generated)
        # Each marker names the element — the JSONField, the nested ArrayField — or says there was
        # none. None of them claims ArrayField is unimplemented.
        @test occursin("# PormG: field 'payloads' on 'Telemetry' (models.py line 6) is an ArrayField " *
                       "of `models.JSONField()`, an element PormG's ArrayField cannot hold — NOT " *
                       "imported", generated)
        @test occursin("# PormG: field 'grid' on 'Telemetry' (models.py line 7) is an ArrayField of " *
                       "`ArrayField(models.IntegerField())`", generated)
        @test occursin("# PormG: field 'loose' on 'Telemetry' (models.py line 8) is an ArrayField " *
                       "with no element field the importer can find", generated)
        @test !occursin("a field type PormG does not implement", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end

    # #429's collision report, when the LATER declaration is an array PormG cannot hold: the outcome
    # clause names that reason, not "has no PormG counterpart", which is false of ArrayField itself.
    collided, key4, existed4 = import_django_source("""
from django.db import models
from django.contrib.postgres.fields import ArrayField

class Lap(models.Model):
    sectors = models.CharField(max_length=5)
    sectors = ArrayField(models.JSONField())
"""; output_file = "arrayfield_943_collision.jl")
    try
        @test occursin("NEITHER reaches the model: the later declaration is an ArrayField whose " *
                       "element PormG's ArrayField cannot hold", collided)
        @test !occursin("has no PormG counterpart", collided)
    finally
        cleanup_import_test!(key4, existed4)
    end

    # `strict_fields = true` still raises for an element PormG cannot hold, naming that element.
    key2, existed2 = temp_import_config!()
    try
        err = @test_throws PormG.InvalidMigrationError import_models_from_django(
            unholdable; db = key2, file = "arrayfield_943_strict.jl", force_replace = true,
            strict_fields = true)
        msg = sprint(showerror, err.value)
        @test occursin("payloads", msg)
        @test occursin("an ArrayField of `models.JSONField()`", msg)
        # `autofields_ignore` matches the Django type, so for an array the advice is broader than
        # this one column — and the message says so.
        @test occursin("which drops EVERY ArrayField in this import", msg)
    finally
        cleanup_import_test!(key2, existed2)
    end

    # ...and no longer raises for one it can: before #943 every ArrayField failed `strict_fields`.
    key3, existed3 = temp_import_config!()
    try
        import_models_from_django("""
from django.db import models
from django.contrib.postgres.fields import ArrayField

class Telemetry(models.Model):
    channels = ArrayField(models.CharField(max_length=10), size=8)
"""; db = key3, file = "arrayfield_943_strict_ok.jl", force_replace = true, strict_fields = true)
        @test occursin("channels = Models.ArrayField(Models.CharField(max_length=10), size=8)",
                       read(joinpath(key3, "arrayfield_943_strict_ok.jl"), String))
    finally
        cleanup_import_test!(key3, existed3)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: ManyToManyField and single-quoted relation targets
# This covers Django relation fields that require a positional target but should
# not be converted to physical *_id columns in the generated PormG model.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer converts many-to-many relations" begin
    django_text = """
from django.db import models

class TeamPrincipal(models.Model):
    username = models.CharField(max_length=150)

class Grand_PRIX(models.Model):
    full_name = models.CharField(max_length=120)

class Grand_prix_group(models.Model):
    authored_by = models.ForeignKey('TeamPrincipal', on_delete=models.SET_NULL, null=True, blank=True, db_constraint=False, related_name='gp_groups')
    gps = models.ManyToManyField(Grand_PRIX, blank=True, related_name='gp_groups')
"""
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        django_text;
        output_file = "many_to_many_django_unit.jl",
    )

    try
        generated = read(generated_path, String)
        @test occursin("authored_by_id = Models.ForeignKey(\"TeamPrincipal\"", generated)
        @test occursin("related_name=\"gp_groups\"", generated)
        @test occursin("gps = Models.ManyToManyField(\"Grand_PRIX\", related_name=\"gp_groups\")", generated)
        @test !occursin("gps_id", generated)
        @test !occursin("'TeamPrincipal'", generated)
        @test !occursin("'gp_groups'", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: quoted string defaults are concrete String values
# This covers empty string defaults such as default='' on TextField, which must
# not leak SubString values into PormG field constructors.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer converts quoted defaults to String" begin
    django_text = """
from django.db import models

class IssueReport(models.Model):
    reply = models.TextField(blank=True, default='')
    status = models.CharField(max_length=20, default='PENDING')
"""
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        django_text;
        output_file = "quoted_defaults_django_unit.jl",
    )

    try
        generated = read(generated_path, String)
        @test occursin("reply = Models.TextField(blank=true, default=\"\")", generated)
        @test occursin("status = Models.CharField(max_length=20, default=\"PENDING\")", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: output_path and django_prefix overrides for foreign apps
# When staging a foreign Django app (its models.py copied into a sibling folder),
# the caller resolves Settings via `db` but must be able to redirect the output
# directory and the generated table-name prefix without mutating the shared
# config. This verifies both overrides and that the resolved config is untouched.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer honors output_path and django_prefix overrides" begin
    # A named config whose Settings carry the "main app" folder and prefix.
    folder = mktempdir()
    out_folder = mktempdir()
    config_key = "unit_django_import_override_key"
    db_dir_existed = isdir(PormG.MODEL_PATH)
    PormG.config[config_key] = PormG.Configuration.Settings(
        db_def_folder = folder,
        django_prefix = "myapp",
    )
    output_file = "override_django_unit.jl"

    django_text = """
from django.db import models

class Pit_board(models.Model):
    city = models.CharField(max_length=250)
"""

    try
        import_models_from_django(
            django_text;
            db = config_key,
            file = output_file,
            output_path = out_folder,       # redirect away from db_def_folder
            django_prefix = "garage",      # override the config's "myapp" prefix
            force_replace = true,
        )

        # The file lands in the override folder, not the config's db_def_folder.
        @test isfile(joinpath(out_folder, output_file))
        @test !isfile(joinpath(folder, output_file))

        generated_text = read(joinpath(out_folder, output_file), String)
        # #1650, #1672: the importer binds every model with a typed global
        # (`Race::Models.ModelType = …`); the expectations below name models, so they read the text
        # with the annotation taken off.
        @test occursin(r"\n[A-Za-z_][A-Za-z0-9_]*::Models\.ModelType = Models\.Model\(", generated_text)
        @test !occursin(r"(?m)^(const )?[A-Za-z_][A-Za-z0-9_]* = Models\.Model\(", generated_text)
        generated = replace(generated_text, "::Models.ModelType = Models.Model(" => " = Models.Model(")
        # #345: the prefix rides in `db_table`, not in the positional slot. The LOGICAL handle is
        # `lowercase(class_name)`, Django's own derivation — and since that is exactly what loading
        # derives from the binding, the importer leaves the positional slot out altogether (#1043).
        @test occursin("\nPit_board = Models.Model(db_table = \"garage_pit_board\"", generated)
        # The old spelling (prefix fused into the positional name) must be gone entirely.
        @test !occursin("Models.Model(\"garage_pit_board\"", generated)
        # The overridden prefix wins over the config's "myapp" — asserted on the db_table VALUE, not
        # merely on the substring's absence. The pre-#345 assertion here was `!occursin("myapp_pit_board")`,
        # which passed both before and after the override was honored: nothing in this file ever
        # contained that string. This one fails if the override is ignored.
        @test !occursin("db_table = \"myapp_pit_board\"", generated)

        # The shared config Settings must be left untouched by the overrides.
        @test PormG.config[config_key].db_def_folder == folder
        @test PormG.config[config_key].django_prefix == "myapp"
    finally
        delete!(PormG.config, config_key)
        isdir(folder) && rm(folder; recursive = true)
        isdir(out_folder) && rm(out_folder; recursive = true)
        if !db_dir_existed && isdir(PormG.MODEL_PATH) && isempty(readdir(PormG.MODEL_PATH))
            rm(PormG.MODEL_PATH)
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#345): the app prefix rides in db_table, not the positional name
# `Settings.django_prefix` is ONE value per connection, so it cannot express the
# `core_` / `access_` / `imports_` of a multi-app project. The prefix therefore
# moves to per-model `db_table`. Every model gains one; the positional slot keeps
# the logical handle; the JULIA BINDING is untouched, because it was always
# derived from `model.name` (the Python class name) and never saw the prefix.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer carries the app prefix in db_table (#345)" begin
    # Two class-naming conventions on purpose: `Pit_lane` (Capitalized_snake_case) and `PitWall`
    # (Django house style). Both must land on Django's own derivation, `class.__name__.lower()`.
    source = """
from django.db import models

class Pit_lane(models.Model):
    full_name = models.CharField(max_length=50)

class PitWall(models.Model):
    city = models.CharField(max_length=10)
"""

    generated, config_key, db_dir_existed = import_django_source(source; django_prefix = "myapp")
    try
        # Logical handle = the binding lowercased (no positional slot, #1043); db_table = the
        # physical Django table.
        @test occursin("\nPit_lane::Models.ModelType = Models.Model(db_table = \"myapp_pit_lane\"", generated)
        @test occursin("\nPitWall::Models.ModelType = Models.Model(db_table = \"myapp_pitwall\"", generated)

        # `PitWall` lowers to "pitwall", NOT "pit_wall" — Django inserts no underscore either, so a
        # camel-cased class still addresses the table Django actually created.
        @test !occursin("\"pit_wall\"", generated)

        # The prefix must be GONE from the positional slot. Without this the change is a no-op that
        # merely also emits db_table.
        @test !occursin("Models.Model(\"myapp_pit_lane\"", generated)
        @test !occursin("Models.Model(\"myapp_pitwall\"", generated)

        # The binding is unchanged by the prefix — it comes from the class name, so it is the same
        # string a consuming app already writes as `M.Pit_lane`.
        @test occursin("Pit_lane::Models.ModelType = Models.Model(", generated)
        @test occursin("PitWall::Models.ModelType = Models.Model(", generated)
        @test !occursin("Myapp_pit_lane", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#345): without a prefix the output is byte-for-byte unchanged
# The un-prefixed path is what every other testset in this file exercises, and it
# is the overwhelmingly common case. Pinning it here states plainly that #345 adds
# a db_table only where a prefix exists to carry — a model with no prefix and no
# Meta.db_table must still emit NO db_table at all.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer emits no db_table without a prefix (#345)" begin
    source = """
from django.db import models

class Pit_lane(models.Model):
    full_name = models.CharField(max_length=50)
"""

    generated, config_key, db_dir_existed = import_django_source(source; django_prefix = nothing)
    try
        @test occursin("\nPit_lane::Models.ModelType = Models.Model(", generated)
        @test !occursin("db_table", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#345): Meta.db_table stays ABSOLUTE, as in Django
# Django's Meta.db_table overrides the derived `<app>_<model>` name outright. That
# precedence has to survive the prefix moving into the same slot — otherwise the
# app label would silently win over an explicitly declared legacy table name.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer keeps Meta.db_table absolute under a prefix (#345)" begin
    source = """
from django.db import models

class Enrolment(models.Model):
    ref_code = models.CharField(max_length=10)

    class Meta:
        db_table = "f1_enrolment_legacy"
"""

    generated, config_key, db_dir_existed = import_django_source(source; django_prefix = "myapp")
    try
        # The declared table wins; the logical handle is still derived from the binding.
        @test occursin("\nEnrolment::Models.ModelType = Models.Model(db_table = \"f1_enrolment_legacy\"", generated)
        # The app prefix must NOT be applied on top of, or instead of, the declared name.
        @test !occursin("myapp_enrolment", generated)
        @test !occursin("myapp_f1_enrolment_legacy", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#345): an auto-derived ManyToMany join table is pinned
# Django names the implicit through table `<the owning model's table>_<field>`
# (`ManyToManyField._get_m2m_db_table`, which reads `opts.db_table`) — so
# `<app>_<model>_<field>` only when the class does NOT declare Meta.db_table.
# PormG's `_many_to_many_table_name` derives `<logical model>_<field>` with the
# app label stripped, so on a prefixed app the ORM addressed a table Django never
# created. The importer is the only place that knows the app label, so it pins.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer pins the ManyToMany join table under a prefix (#345)" begin
    source = """
from django.db import models

class Pit_lane(models.Model):
    full_name = models.CharField(max_length=50)

class PitWall(models.Model):
    lanes = models.ManyToManyField(Pit_lane)
    regions = models.ManyToManyField(Pit_lane, db_table="legacy_regions")
    links = models.ManyToManyField(Pit_lane, through='Link')

class Link(models.Model):
    wall = models.ForeignKey(PitWall, on_delete=models.CASCADE)
    lane = models.ForeignKey(Pit_lane, on_delete=models.CASCADE)

class Enrolment(models.Model):
    crews = models.ManyToManyField(Pit_lane)

    class Meta:
        db_table = "f1_enrolment_legacy"
"""

    generated, config_key, db_dir_existed = import_django_source(source; django_prefix = "myapp")
    try
        # Django's spelling for the implicit table: <app>_<lowercased class>_<field>.
        @test occursin("lanes = Models.ManyToManyField(\"Pit_lane\", db_table=\"myapp_pitwall_lanes\")", generated)
        # A db_table written in the Django source is authoritative — never overwritten by the prefix.
        @test occursin("db_table=\"legacy_regions\"", generated)
        @test !occursin("myapp_legacy_regions", generated)
        @test !occursin("myapp_pitwall_regions", generated)

        # Django derives the join table from `opts.db_table` (`ManyToManyField._get_m2m_db_table`),
        # NOT from the app label + class name. With a Meta.db_table the two diverge, and composing
        # the prefix with the class name would name a table that does not exist.
        @test occursin("crews = Models.ManyToManyField(\"Pit_lane\", db_table=\"f1_enrolment_legacy_crews\")", generated)
        @test !occursin("myapp_enrolment_crews", generated)

        # `through=` means the join table IS the through model's table; Django ignores db_table
        # entirely there, so pinning one would write a false claim into the artifact.
        @test occursin("links = Models.ManyToManyField(\"Pit_lane\", through=\"Link\")", generated)
        @test !occursin("myapp_pitwall_links", generated)
        # The through model is a real table of its own and gets the app label like any other.
        @test occursin("\nLink::Models.ModelType = Models.Model(db_table = \"myapp_link\"", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#345): no join-table pin without a prefix
# Without a configured prefix the app label is unknown, so there is nothing to
# reproduce Django's `<app>_…` spelling from. Guessing would be worse than the
# existing derivation, so the M2M field must be left exactly as it was.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer leaves the ManyToMany join table derived without a prefix (#345)" begin
    source = """
from django.db import models

class Pit_lane(models.Model):
    full_name = models.CharField(max_length=50)

class PitWall(models.Model):
    lanes = models.ManyToManyField(Pit_lane)
"""

    generated, config_key, db_dir_existed = import_django_source(source; django_prefix = nothing)
    try
        @test occursin("lanes = Models.ManyToManyField(\"Pit_lane\")", generated)
        @test !occursin("db_table", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end

    # An EMPTY prefix is the absence of one, and the M2M pin must agree with `Model_to_str` about
    # that (#345). Gating on a bare `!== nothing` here would compose `string("", "_", "pitwall")` and
    # pin `_pitwall_lanes` — a table with a leading underscore that nothing creates, emitted into a file
    # that otherwise looks unprefixed.
    generated_empty, key_empty, existed_empty = import_django_source(source; django_prefix = "")
    try
        @test occursin("lanes = Models.ManyToManyField(\"Pit_lane\")", generated_empty)
        @test !occursin("db_table", generated_empty)
        @test !occursin("_pitwall", generated_empty)
        # ...and identical to the genuinely-unset run, which is the contract.
        @test generated_empty == generated
    finally
        cleanup_import_test!(key_empty, existed_empty)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#345): an underscore-prefixed class still produces a file that LOADS
# `_validate_positional_model_name` rejects a leading-underscore positional name
# REGARDLESS of db_table (#306). Moving the app prefix out of that slot therefore
# re-exposed the class of name the prefix used to mask: `class _Internal` under
# prefix "myapp" emitted the loadable `Model("myapp__internal")` before, and would
# emit `Model("_internal", …)` — a ModelDefinitionError at include time — after.
# The positional slot is free to drop the underscore precisely because db_table is
# now pinning the real table, which is the same trade `inspectdb` already makes.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer emits a loadable file for an underscore-prefixed class (#345)" begin
    source = """
from django.db import models

class _Internal(models.Model):
    full_name = models.CharField(max_length=5)

class ___(models.Model):
    amount = models.CharField(max_length=5)
"""
    output_file = "django_345_underscore_unit.jl"
    config_key, db_dir_existed = temp_import_config!(django_prefix = "myapp")

    try
        import_models_from_django(source; db = config_key, file = output_file, force_replace = true)
        generated = read(joinpath(config_key, output_file), String)

        # The physical table keeps the underscore Django gave it; the logical handle drops it.
        @test occursin("Models.Model(\"internal\", db_table = \"myapp__internal\"", generated)
        @test !occursin("Models.Model(\"_internal\"", generated)

        # An ALL-underscore class strips to the empty string, which as a positional name silently
        # means "derive from the binding". The sanitizer's placeholder (`col`) is used instead —
        # free to be arbitrary precisely because db_table carries the real table. It is then exactly
        # the binding lowercased, so the short form omits it (#1043) — while `_Internal` above keeps
        # "internal", which is NOT what its binding would derive.
        @test occursin("\nCol::Models.ModelType = Models.Model(db_table = \"myapp____\"", generated)
        @test !occursin("Models.Model(\"___\"", generated)

        # The assertion that actually matters: the file loads. String-matching the output cannot
        # establish this — the pre-#345 spelling rendered fine and threw on include.
        sandbox = Module()
        Core.eval(sandbox, Meta.parse(generated))
        m = Core.eval(sandbox, :(django_345_underscore_unit._Internal))
        @test PormG.model_table_name(m) == "myapp__internal"
        @test m.name == "internal"

        allunder = Core.eval(sandbox, :(django_345_underscore_unit.Col))
        @test PormG.model_table_name(allunder) == "myapp____"
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#1043): the positional name is omitted, and the models load the same
# The importer emits `Race = Models.Model(db_table = "racing_race", …)`: the logical name is exactly
# what `set_models` derives from the binding, so writing it out was redundant. Loaded side by side
# with the explicit spelling (the pre-#1043 output), every name-derived property must agree — the
# logical name, the table, the reverse accessors, and the ManyToMany join table and join columns.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer omits the positional name the binding derives (#1043)" begin
    source = """
from django.db import models

class Circuit(models.Model):
    name = models.CharField(max_length=50)

class Driver(models.Model):
    surname = models.CharField(max_length=50)

class Race(models.Model):
    circuit = models.ForeignKey(Circuit, on_delete=models.CASCADE)
    drivers = models.ManyToManyField(Driver)
"""
    output_file = "django_1043_short_name_unit.jl"
    generated, config_key, db_dir_existed = import_django_source(source; django_prefix = "racing",
                                                                 output_file = output_file)
    try
        # No positional string anywhere: every model's name equals its binding lowercased.
        @test occursin("\nRace::Models.ModelType = Models.Model(db_table = \"racing_race\",\n  id = Models.IDField(),", generated)
        @test !occursin(r"Models\.Model\(\"", generated)

        # The explicit spelling, rebuilt by putting each derived name back in the positional slot —
        # byte-for-byte what the importer emitted before #1043.
        explicit = replace(generated, r"\n(\w+)::Models\.ModelType = Models\.Model\(" =>
                           s -> (b = match(r"\n(\w+)::", s).captures[1];
                                 "\n$(b)::Models.ModelType = Models.Model(\"$(lowercase(b))\", "))
        @test occursin("\nRace::Models.ModelType = Models.Model(\"race\", db_table = \"racing_race\",", explicit)

        # Load each spelling into its own sandbox and register it. `invokelatest`: the module was
        # just created by `Core.eval`, so its bindings are newer than this testset's world (#211).
        function load(text)
            sandbox = Module()
            Core.eval(sandbox, Meta.parse(text))
            mod = Core.eval(sandbox, :(django_1043_short_name_unit))
            Base.invokelatest(Models.set_models, mod, config_key)
            return mod
        end
        short_mod, long_mod = load(generated), load(explicit)
        settings = PormG.config[config_key]
        # Same world-age reason: read the bindings through `invokelatest`, never `short_mod.Race`.
        modelof(mod, sym) = Base.invokelatest(getfield, mod, sym)
        short = (; (b => modelof(short_mod, b) for b in (:Circuit, :Driver, :Race))...)
        long = (; (b => modelof(long_mod, b) for b in (:Circuit, :Driver, :Race))...)

        for binding in (:Circuit, :Driver, :Race)
            s, l = getfield(short, binding), getfield(long, binding)
            # The name was never written, so registration filled it from the binding.
            @test s.name == l.name == lowercase(String(binding))
            @test PormG.model_table_name(s) == PormG.model_table_name(l)
            @test sort(collect(keys(s.related_objects))) == sort(collect(keys(l.related_objects)))
        end
        # Non-vacuous: the FK and the M2M both put a reverse accessor on their target.
        @test haskey(short.Circuit.related_objects, "race")
        @test haskey(short.Driver.related_objects, "race")

        # The M2M join table is pinned by the importer; its join COLUMNS are derived from the model
        # name, which is the part a name/binding drift would change.
        s_m2m, l_m2m = short.Race.fields["drivers"], long.Race.fields["drivers"]
        @test Models._many_to_many_table_name(short.Race, "drivers", s_m2m, settings) ==
              Models._many_to_many_table_name(long.Race, "drivers", l_m2m, settings) == "racing_race_drivers"
        for (s, l) in ((short.Race, long.Race), (short.Driver, long.Driver))
            @test Models._many_to_many_column_name(s, "id") == Models._many_to_many_column_name(l, "id")
        end
        @test Models._many_to_many_column_name(short.Race, "id") == "race_id"
        @test Models._many_to_many_column_name(short.Driver, "id") == "driver_id"
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Model_to_str (#1043): `omit_derived_name` drops the name only where the binding derives it
# The omission is safe exactly when `format_model_name(binding)` reproduces the name. Every other
# case must keep it: a binding the caller chose, a deduplicated name or binding, a leading underscore
# stripped from the logical handle. The default (`false`, inspectdb's) must not change at all, and the
# commented-out stub keeps the name because it is edited by hand.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Model_to_str omit_derived_name keeps every name the binding would not derive (#1043)" begin
    fields() = Dict{String, PormG.PormGField}("id" => Models.IDField())
    plain = Models.Model("Circuit", fields())
    render(m; kw...) = Models.Model_to_str(m; omit_derived_name = true, kw...)

    # Short form, with nothing, a db_table, or managed = false in front of the fields.
    @test render(plain) == "Circuit::Models.ModelType = Models.Model(\n  id = Models.IDField())"
    pinned = Models.Model("Circuit", fields())
    Models._apply_db_table!(pinned, "racing_circuit")
    @test render(pinned) == "Circuit::Models.ModelType = Models.Model(db_table = \"racing_circuit\",\n  id = Models.IDField())"
    unmanaged = Models.Model("circuit"; managed = false, id = Models.IDField())
    @test render(unmanaged) == "Circuit::Models.ModelType = Models.Model(managed = false,\n  id = Models.IDField())"

    # The default is the explicit form, byte-for-byte — the inspectdb path.
    @test Models.Model_to_str(plain) == "Circuit::Models.ModelType = Models.Model(\"circuit\",\n  id = Models.IDField())"

    # A binding the caller chose, which does not lowercase to the name.
    @test render(plain; binding = "Track") == "Track::Models.ModelType = Models.Model(\"circuit\",\n  id = Models.IDField())"

    # A deduplicated NAME: "circuit" is taken, so the handle becomes "circuit2" (and the real table is
    # pinned) — while the binding is still `Circuit`.
    @test render(plain; taken_names = Set(["circuit"])) ==
          "Circuit::Models.ModelType = Models.Model(\"circuit2\", db_table = \"circuit\",\n  id = Models.IDField())"
    # A deduplicated BINDING: `Circuit` is taken, so it becomes `Circuit2` while the name stays.
    @test render(plain; taken_bindings = Set(["Circuit"])) ==
          "Circuit2::Models.ModelType = Models.Model(\"circuit\",\n  id = Models.IDField())"

    # A leading underscore stripped from the handle: `_Internal` would derive "_internal".
    under = Models.Model("_Internal", fields())
    Models._apply_db_table!(under, "myapp__internal")
    @test render(under) == "_Internal::Models.ModelType = Models.Model(\"internal\", db_table = \"myapp__internal\",\n  id = Models.IDField())"
    # …and with NO table pinned, where the name is the unstripped "_internal" and so DOES equal the
    # binding lowercased. The no-name form would load a model the positional #306 gate refuses, so
    # the spelling stays exactly what it was.
    @test render(Models.Model("_Internal", fields())) ==
          "_Internal::Models.ModelType = Models.Model(\"_internal\",\n  id = Models.IDField())"

    # The commented-out stub keeps the name.
    empty_model = Models.Model("Circuit", Dict{String, PormG.PormGField}())
    @test endswith(render(empty_model), "\n# Circuit::Models.ModelType = Models.Model(\"circuit\")")
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: Python None defaults map to a null (nothing) default
# Regression for default=None on a ForeignKey, which crashed the importer:
# parse_value returned the literal "None" string, and ForeignKey's typed default
# converter then tried parse(Int64, "None"). None must import as a null default
# (nothing) and be omitted from the generated field, never leaked as a string.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer maps Python None defaults to nothing" begin
    django_text = """
from django.db import models

class Grid_map_ext(models.Model):
    ord = models.IntegerField(default=0)

class Grid_map_rate(models.Model):
    plan = models.ForeignKey('Grid_map_ext', on_delete=models.SET_DEFAULT, default=None, blank=True, null=True, db_constraint=False)
"""
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        django_text;
        output_file = "none_default_django_unit.jl",
    )

    try
        generated = read(generated_path, String)
        # The foreign key still imports, keeping its non-null options...
        @test occursin("plan_id = Models.ForeignKey(\"Grid_map_ext\"", generated)
        @test occursin("db_constraint=false", generated)
        # ...but None must never surface as a literal default value.
        @test !occursin("default=None", generated)
        @test !occursin("default=\"None\"", generated)

        # #287: Django's `SET_DEFAULT, default=None` on a nullable FK denotes "set the FK to
        # NULL", which is SET_NULL. It used to import verbatim as SET_DEFAULT-with-no-default —
        # a combination PormG now rejects at set_models, so the generated file would not load at
        # all, and regenerating produced the same broken file. The importer translates it.
        # Registering the old output raised ModelDefinitionError, so the generated module could
        # not be used at all; that rejection is pinned in test_alignment_sqlite.jl. Here we pin
        # the other half: the importer no longer produces that shape.
        @test occursin("on_delete=SET_NULL", generated)
        @test !occursin("on_delete=SET_DEFAULT", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: positive small integers map to PositiveSmallIntegerField
# This covers Django's PositiveSmallIntegerField (a real PormG SMALLINT field)
# plus callable JSON defaults such as default=list, which import to a concrete
# JSON default.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer converts positive small integer fields" begin
    django_text = """
from django.db import models

class Media_programme(models.Model):
    programme_code = models.CharField(max_length=50, unique=True, db_index=True)
    target_tier = models.PositiveSmallIntegerField(default=3)
    allowed_kinds = models.JSONField(default=list, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
"""
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        django_text;
        output_file = "positive_small_integer_django_unit.jl",
    )

    try
        generated = read(generated_path, String)
        @test occursin("programme_code = Models.CharField(max_length=50, unique=true, db_index=true)", generated)
        @test occursin("target_tier = Models.PositiveSmallIntegerField(default=3)", generated)
        @test occursin("allowed_kinds = Models.JSONField(blank=true, default=\"[]\")", generated)
        @test occursin("created_at = Models.DateTimeField(auto_now_add=true)", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: positive integers map to PositiveIntegerField
# Regression for an UndefVarError(:PositiveIntegerField) raised while importing a
# Django model with models.PositiveIntegerField. The class keeps the shape that
# surfaced the bug, including a FileField with a callable upload_to.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer converts positive integer fields" begin
    django_text = """
from django.db import models

class Tab_media_message(models.Model):
    body_text = models.TextField()

class TeamPrincipal(models.Model):
    login = models.CharField(max_length=120)

class Tab_media_attachment(models.Model):
    thread_msg = models.ForeignKey(Tab_media_message, on_delete=models.CASCADE, related_name='attachments')
    uploaded_by = models.ForeignKey(TeamPrincipal, on_delete=models.RESTRICT, related_name='media_attachments')
    upload_file = models.FileField(upload_to=media_attachment_upload_to)
    original_full_name = models.CharField(max_length=255)
    content_type = models.CharField(max_length=120, blank=True, default='')
    size_bytes = models.PositiveIntegerField(default=0)
    created_at = models.DateTimeField(auto_now_add=True)
"""
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        django_text;
        output_file = "positive_integer_django_unit.jl",
    )

    try
        generated_text = read(generated_path, String)
        # #1650, #1672: the importer binds every model with a typed global
        # (`Race::Models.ModelType = …`); the expectations below name models, so they read the text
        # with the annotation taken off.
        @test occursin(r"\n[A-Za-z_][A-Za-z0-9_]*::Models\.ModelType = Models\.Model\(", generated_text)
        @test !occursin(r"(?m)^(const )?[A-Za-z_][A-Za-z0-9_]* = Models\.Model\(", generated_text)
        generated = replace(generated_text, "::Models.ModelType = Models.Model(" => " = Models.Model(")
        @test occursin("\nTab_media_attachment = Models.Model(", generated)
        @test occursin("size_bytes = Models.PositiveIntegerField(default=0)", generated)
        @test occursin("thread_msg_id = Models.ForeignKey(\"Tab_media_message\"", generated)
        @test occursin("uploaded_by_id = Models.ForeignKey(\"TeamPrincipal\"", generated)
        @test occursin("created_at = Models.DateTimeField(auto_now_add=true)", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: callable datetime defaults map to auto_now_add
# This covers default=timezone.now (and equivalent current-time callables), which
# have no literal value and must not be passed verbatim to DateTimeField.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer maps callable datetime defaults to auto_now_add" begin
    django_text = """
from django.db import models
from django.utils import timezone

class Tab_media_request(models.Model):
    caption = models.CharField(max_length=200)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)
    principal_read_at = models.DateTimeField(null=True, blank=True)
    last_response_at = models.DateTimeField(default=timezone.now)
    event_date = models.DateField(default=datetime.now)
"""
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        django_text;
        output_file = "callable_datetime_defaults_unit.jl",
    )

    try
        generated = read(generated_path, String)
        @test occursin("last_response_at = Models.DateTimeField(auto_now_add=true)", generated)
        @test occursin("event_date = Models.DateField(auto_now_add=true)", generated)
        @test occursin("created_at = Models.DateTimeField(auto_now_add=true)", generated)
        @test occursin("updated_at = Models.DateTimeField(auto_now=true)", generated)
        @test occursin("principal_read_at = Models.DateTimeField(blank=true, null=true)", generated)
        @test !occursin("timezone.now", generated)
        @test !occursin("datetime.now", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: content strings use the same conversion path as files
# This covers callers that already loaded model.py text before invoking the
# importer and verifies the output remains equivalent for representative fields.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer accepts model text string input" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_from_txt.txt")
    model_text = django_to_string(fixture)
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        model_text;
        output_file = "django_models_from_string_unit.jl",
    )

    try
        generated_text = read(generated_path, String)
        # #1650, #1672: the importer binds every model with a typed global
        # (`Race::Models.ModelType = …`); the expectations below name models, so they read the text
        # with the annotation taken off.
        @test occursin(r"\n[A-Za-z_][A-Za-z0-9_]*::Models\.ModelType = Models\.Model\(", generated_text)
        @test !occursin(r"(?m)^(const )?[A-Za-z_][A-Za-z0-9_]* = Models\.Model\(", generated_text)
        generated = replace(generated_text, "::Models.ModelType = Models.Model(" => " = Models.Model(")
        @test occursin("module django_models_from_string_unit", generated)
        @test occursin("\nGrand_PRIX = Models.Model(", generated)
        @test occursin("online_booking = Models.CharField(max_length=1", generated)
        @test occursin("\nTeamPrincipal = Models.Model(", generated)
        @test occursin("\nIssueReport = Models.Model(", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: output goes to settings.db_def_folder, not the config key
# Regression for the importer treating the `db` config key as the output
# directory. With a named key whose Settings point at a different folder, the
# generated file must land in db_def_folder and no directory named after the
# key may be created.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer writes to settings.db_def_folder for named keys" begin
    folder = mktempdir()
    config_key = "unit_django_import_named_key"
    db_dir_existed = isdir(PormG.MODEL_PATH)
    PormG.config[config_key] = PormG.Configuration.Settings(
        db_def_folder = folder,
        django_prefix = nothing,
    )
    output_file = "named_key_django_unit.jl"

    django_text = """
from django.db import models

class Circuit(models.Model):
    name = models.CharField(max_length=120)
"""

    try
        import_models_from_django(
            django_text;
            db = config_key,
            file = output_file,
            force_replace = true,
        )

        # The file must be written under the configured folder...
        @test isfile(joinpath(folder, output_file))
        # ...and the config key must not be materialized as a directory.
        @test !ispath(config_key)
    finally
        delete!(PormG.config, config_key)
        isdir(folder) && rm(folder; recursive = true)
        ispath(config_key) && rm(config_key; recursive = true)
        if !db_dir_existed && isdir(PormG.MODEL_PATH) && isempty(readdir(PormG.MODEL_PATH))
            rm(PormG.MODEL_PATH)
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: force_replace guards existing generated model files
# This verifies that a second import does not overwrite an existing output file
# unless callers explicitly opt in with force_replace=true.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer preserves output when force_replace is false" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_from_txt.txt")
    output_file = "django_models_force_replace_guard.jl"
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = output_file,
        force_replace = true,
    )

    try
        sentinel = "# sentinel generated file content\n"
        write(generated_path, sentinel)

        import_models_from_django(
            fixture;
            db = config_key,
            file = output_file,
            force_replace = false,
        )

        @test read(generated_path, String) == sentinel
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: line endings and stray whitespace do not truncate a class (#340)
# `import_models_from_django` accepts source as CONTENT, not only as a path, and
# only the path branch runs the reader that normalizes line endings. A statement
# indented no further than its class header closes that class — so a line holding
# just a `\r` (or a form feed, PEP 8's page separator) read as an empty statement
# at indent 0 and silently discarded every field after it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer is not truncated by CRLF or stray whitespace lines" begin
    lf = """
    from django.db import models


    class Batch(models.Model):
        filename = models.CharField(max_length=255)

        sha256 = models.CharField(max_length=64)

        created_at = models.DateTimeField(auto_now_add=True)
    """

    # Same source three ways: LF, CRLF, and with a form feed on an otherwise blank line.
    variants = Dict(
        "lf" => lf,
        "crlf" => replace(lf, "\n" => "\r\n"),
        "formfeed" => replace(lf, "\n\n" => "\n\f\n"),
    )

    for (label, src) in variants
        config_key, db_dir_existed = temp_import_config!()
        output_file = "django_lineendings_$(label).jl"
        try
            import_models_from_django(src; db = config_key, file = output_file, force_replace = true)
            generated = read(joinpath(config_key, output_file), String)

            # All three fields survive in every variant. Before the fix the CRLF and form-feed
            # variants kept only `filename` — the class was closed by the blank line.
            @test occursin("filename = Models.CharField(max_length=255)", generated)
            @test occursin("sha256 = Models.CharField(max_length=64)", generated)
            @test occursin("created_at = Models.DateTimeField(auto_now_add=true)", generated)
        finally
            cleanup_import_test!(config_key, db_dir_existed)
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: a field is a LOGICAL statement, not a physical line (#340)
# The importer matched fields with a per-line regex requiring `= models.X(...)`
# to open AND close on one line, with no else branch — so a wrapped definition
# (ordinary Django formatting, and what `black` emits) was dropped in SILENCE.
# This is the highest-severity failure the importer had: the generated file
# looks complete and loads fine while the schema is missing columns.
# ─────────────────────────────────────────────────────────────────────────────
# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#346): a TRAILING COMMA must not clobber the relation target
#
# Python allows a trailing comma on every call and PEP 8 encourages one on a wrapped argument list,
# so this is the shape a well-formatted Django FK actually has. The whitespace between that comma and
# the `)` left `split_field_options`' buffer non-empty, so it pushed an all-blank token —
# and `parse_field_args` reads a token with no `=` as the POSITIONAL argument, which overwrote the
# target with "". The generated file then carried `Models.ForeignKey("", …)`, which throws at
# `set_models`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer keeps the relation target through a trailing comma (#346)" begin
    source = """
from django.db import models

class Race_venue(models.Model):
    full_name = models.CharField(max_length=80)

class Audit_log(models.Model):
    venue = models.ForeignKey(
        Race_venue, on_delete=models.SET_NULL, null=True, blank=True,
        db_constraint=False,
    )
    action_name = models.CharField(max_length=80,)
    table_ref = models.CharField(
        max_length=80,
        null=True,
    )
"""

    generated, config_key, db_dir_existed = import_django_source(source;
                                                                output_file = "trailing_comma.jl")
    try
        # The relation survives, with every keyword that followed it.
        @test occursin("venue_id = Models.ForeignKey(\"Race_venue\"", generated)
        @test !occursin("Models.ForeignKey(\"\"", generated)
        @test occursin("db_constraint=false", generated)
        @test occursin("null=true", generated)

        # A trailing comma on a non-relation field never had a target to clobber, but its options
        # must survive the same way — this is the parser, not the relation path.
        @test occursin("action_name = Models.CharField(max_length=80)", generated)
        @test occursin("table_ref = Models.CharField(max_length=80, null=true)", generated)

        # And the file loads: `ForeignKey("")` did not, which is how this stayed invisible.
        sandbox = Module()
        Core.eval(sandbox, Meta.parse(generated))
        @test Core.eval(sandbox, :(isdefined(trailing_comma, :Audit_log)))
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#346): two classes differing only in case are refused
#
# Both name the Django model `spectator` and derive the same table, so the second used to overwrite the
# first in the class index — leaving two declarations pointing at one table and a binding nothing
# could reach. Django refuses such a project outright ("Conflicting 'spectator' models in application"),
# so there is nothing to disambiguate toward.
#
# Tested HERE, on the single-app arity, because that is where it is a breaking change: an existing
# caller regenerating an unchanged models.py now gets an error where they used to get a file. The
# `UPGRADING.md` entry claims exactly that, and a claim about the single-app path needs a single-app
# test behind it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer refuses two classes differing only in case (#346)" begin
    source = """
from django.db import models

class Spectator(models.Model):
    full_name = models.CharField(max_length=40)

class spectator(models.Model):
    spare = models.CharField(max_length=40)
"""
    config_key, db_dir_existed = temp_import_config!()
    try
        err = nothing
        try
            import_models_from_django(source; db = config_key, file = "case_single.jl",
                                      force_replace = true)
        catch e
            err = e
        end
        @test err isa PormG.InvalidMigrationError
        msg = sprint(showerror, err)
        @test occursin("differ only in case", msg)
        @test occursin("Spectator", msg)
        @test occursin("spectator", msg)
        # Nothing is written — a half-import that drops one of the two would be worse than an error.
        @test !isfile(joinpath(config_key, "case_single.jl"))
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end

    # The ordinary case is untouched: names that merely SHARE a prefix, or differ by more than case,
    # still import side by side.
    ok = """
from django.db import models

class Spectator(models.Model):
    full_name = models.CharField(max_length=40)

class SpectatorHistory(models.Model):
    obs = models.CharField(max_length=40)
"""
    config_key2, existed2 = temp_import_config!()
    try
        import_models_from_django(ok; db = config_key2, file = "case_ok.jl", force_replace = true)
        generated = read(joinpath(config_key2, "case_ok.jl"), String)
        @test occursin("\nSpectator::Models.ModelType = Models.Model(", generated)
        @test occursin("\nSpectatorHistory::Models.ModelType = Models.Model(", generated)
    finally
        cleanup_import_test!(config_key2, existed2)
    end
end

@testset "Django importer reads fields wrapped across physical lines" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_statement_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_statement_forms_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # The three-line ForeignKey arrives whole, target and all keyword arguments intact.
        @test occursin("created_by_id = Models.ForeignKey(\"TeamPrincipal\"", generated)
        @test occursin("on_delete=SET_NULL", generated)
        @test occursin("blank=true", generated)
        @test occursin("null=true", generated)

        # Control (passes before and after): a single-line FK was never affected. Present so a
        # failure of the four assertions above is unambiguously about *wrapping*, not about FKs.
        @test occursin("batch_id = Models.ForeignKey(\"ImportBatch\"", generated)

        # A wrapped `models.Q(...)` inside a method body must not be read as a field. Doing so
        # resolved `getfield(Models, :Q)` and threw, aborting the import and losing every later
        # model — so the strongest assertion is simply that the LAST class exists at all.
        @test occursin("ImportRow::Models.ModelType = Models.Model(", generated)
        # Anchored on the assignment, not the bare substring: a later fixture field named
        # `condition` or `second` would otherwise flip this into a false failure.
        @test !occursin("cond = ", generated)

        # django-stubs annotation on the left-hand side does not hide the field.
        @test occursin("annotated = Models.CharField(max_length=11)", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: string- and comment-aware scanning (#340)
# Comments used to be stripped from the first `#` on a line regardless of
# strings, truncating `default="#fff"`; and the reader globally rewrote every
# apostrophe to a double quote, corrupting any value containing one. Both are
# now handled by the shared scanner rather than by regex and blunt replace.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer does not corrupt values containing # or apostrophes" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_statement_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_statement_scanner_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # `#` inside a string literal is data, not the start of a comment.
        @test occursin("color = Models.CharField(max_length=7, default=\"#fff\")", generated)

        # The apostrophe is asserted in a RETAINED parameter. Before the fix the reader rewrote
        # every `'` to `"`, so this emitted `default="Don"t stop"`. Putting it in help_text would
        # not discriminate — help_text is dropped by parameters_ignore either way.
        @test occursin("default=\"Don't stop\"", generated)

        # Choices given as a LIST. The old option splitter counted only parentheses, so `[` was
        # invisible: it split at the comma BETWEEN the two bracketed tuples, and the second choice
        # was silently discarded. Asserting on the labels rather than the exact rendering — the
        # keys keep their Python quote characters as literal text, which is pre-existing
        # `parse_choices` behaviour this change does not touch (see #342).
        @test occursin("Upload", generated)
        @test occursin("Sheets", generated)
        @test occursin("choices=", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: nested classes and module-level tail code do not leak (#340)
# `parse_class` set `inside_class = true` and never reset it, so a nested
# `class Source(models.TextChoices)` and every module-level statement following
# the last model were appended to the preceding class's field list. Class
# structure now comes from indentation, so a block ends where the source says.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer isolates nested classes and trailing module code" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_statement_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_statement_blocks_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # Module-level code after the last class belongs to no model. These two are the
        # assertions that genuinely fail with the old flag-based parser, which appended
        # every trailing statement to whichever class it saw last. The two local names are
        # deliberately non-overlapping so neither assertion is implied by the other.
        @test !occursin("LEAKED", generated)
        @test !occursin("module_tail_local", generated)

        # A method's locals are not fields either.
        @test !occursin("helper_local", generated)

        # `Meta.unique_together` is read from the isolated Meta block. The fixture's ImportBatch
        # docstring contains `unique_together = ("filename", "sha256")` naming two REAL fields, so
        # a parser scanning the whole class body resolves them and attaches a constraint that
        # ImportBatch never declared. Both halves are asserted.
        @test occursin(
            "constraints = [Models.UniqueConstraint(fields = (\"batch_id\", \"row_number\",))]",
            generated,
        )
        @test !occursin("UniqueConstraint(fields = (\"filename\", \"sha256\",))", generated)

        # Nested class isolation asserted STRUCTURALLY. It has no signature in the generated text
        # — enum members were never `models.X(...)`, so `!occursin("UPLOAD")` passes with or
        # without the fix — but the parse tree shows it directly.
        parsed = PormG.Migrations.parse_class(read(fixture, String))
        batch = only(filter(c -> c.name == "ImportBatch", parsed))
        @test "Source" in [n.name for n in batch.nested]
        @test isempty(filter(s -> occursin("UPLOAD", s.text), batch.body))
        @test count("Models.Model(", generated) == 3
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: an unreadable field-shaped statement is reported (#340)
# The point of #340 is not merely "parse wrapped calls" — it is "never drop a
# field-shaped statement in silence". An assignment whose right-hand side is a
# call the importer cannot read (a field imported directly rather than through
# `models.`) is warned with its source line so the author can port it by hand.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer warns on a field-shaped statement it cannot read" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_statement_forms.txt")
    config_key, db_dir_existed = temp_import_config!()
    output_file = "django_statement_warn_unit.jl"

    try
        # The warning carries the field name as STRUCTURED metadata, not inside the message, so
        # assert on `kwargs` — a message-only matcher would silently stop discriminating.
        logs, _ = Test.collect_test_logs() do
            import_models_from_django(
                fixture; db = config_key, file = output_file, force_replace = true,
            )
        end
        unreadable = [r for r in logs
                      if r.level == Logging.Warn && occursin("field-shaped call", string(r.message))]
        named = [get(Dict(r.kwargs), :field, nothing) for r in unreadable]

        # The fixture's `tags = HStoreField()` is a field-shaped call that cannot be read. (It was
        # `ArrayField(...)` until #943 made that one readable; PormG refuses hstore outright, so
        # this example stays unreadable.)
        @test "tags" in named

        # ...and so is `direct_fk = ForeignKey(...)`. It is asserted separately because
        # `ForeignKey` does NOT end in "Field": a predicate keyed on that suffix alone stays
        # silent here, which drops the single most important field type without a word. The
        # relation family straddles both suffixes — OneToOneField/ManyToManyField end in
        # "Field", ForeignKey and django-mptt's TreeForeignKey do not.
        @test "direct_fk" in named

        # ...and it must stay QUIET about everything that is not a field. Warning on every
        # unreadable assignment buried the one real finding under manager wiring and method
        # locals — which is the silent drop this issue exists to remove, wearing a hat.
        @test !("objects" in named)      # ImportBatchQuerySet.as_manager() is a manager
        @test !("helper_local" in named) # lives in a method body
        @test !("cond" in named)         # ditto, and it used to abort the whole import
        @test length(unreadable) == 2

        # The import completed despite the warning.
        generated = read(joinpath(config_key, output_file), String)
        # `tags` must not become a COLUMN. Since #341 the word does appear in the file — in a
        # `# PormG:` marker naming the field — which is the point: the gap is recorded in the
        # artifact, not only in a console warning that scrolls away. So assert the absence of the
        # DECLARATION, which is what this test always meant, rather than the absence of the word.
        @test !occursin("tags = Models.", generated)
        @test occursin("# PormG: field 'tags' on 'ImportBatch'", generated)
        @test occursin("ImportBatch::Models.ModelType = Models.Model(", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: Meta.db_table pins the physical table (#341)
# The importer read exactly ONE Meta option before this. A model declaring
# `db_table` therefore generated a declaration addressing a table that does not
# exist — the schema was wrong, and nothing said so.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reads Meta.db_table" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_meta_db_table_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # The positional slot stays the LOGICAL name while `db_table` carries the physical one —
        # the #59 split. Asserted as ONE string so a regression emitting only half fails here.
        @test occursin(
            "\nEnrolment::Models.ModelType = Models.Model(db_table = \"f1_enrolment_legacy\"",
            generated,
        )

        # A model that declares no db_table must not acquire one.
        @test !occursin(r"\n(const )?Crew(::Models\.ModelType)? = Models\.Model\(db_table", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: a computed Meta.db_table is refused, not applied (#341)
# `parse_value` returns anything it cannot classify verbatim, so applying the
# option without a literal check would pin the table name to the expression's
# own source text (`LEGACY_TABLE`). The model still imports.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer refuses a non-literal Meta.db_table" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_meta_db_table_computed_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # The expression's source text must never reach a `db_table=` kwarg, quoted or bare.
        @test !occursin("db_table = \"LEGACY_TABLE\"", generated)
        @test !occursin("db_table = LEGACY_TABLE", generated)

        # ...and the model is still imported, under its derived name, with the reason stated.
        @test occursin("\nLegacy::Models.ModelType = Models.Model(", generated)
        @test occursin("# PormG: Meta.db_table on 'Legacy' is not a string literal", generated)

        # A TRIPLE-quoted literal is the case a naive "starts with a quote" test lets through:
        # `parse_value` strips one character per side, so the value keeps two stray quotes.
        @test !occursin("arch_legacy", generated)
        @test occursin("# PormG: Meta.db_table on 'Archived' is not a string literal", generated)
        @test occursin("\nArchived::Models.ModelType = Models.Model(", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: Meta.constraints, accepted by whitelist (#341)
# The modern Django spelling of composite uniqueness. Argument acceptance is a
# whitelist rather than a blacklist because the failure direction is asymmetric:
# a `condition=` partial index imported as an unconditional one starts silently
# rejecting rows the live database accepts.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer converts Meta.constraints and rejects what it cannot express" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_meta_constraints_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # The plain constraint is imported with its Django name, and `crew_ref` is resolved to the
        # imported `crew_ref_id` column — FK fields gain that suffix at import.
        @test occursin(
            "constraints = [Models.UniqueConstraint(fields = (\"licence_no\", \"crew_ref_id\",), " *
            "name = \"uniq_engineer_licence_crew\")",
            generated,
        )
        # #934: the partial and the functional one are imported with their text — the partial's
        # `Q(enabled=True)` in Django's own spelling (#934 commit 4), the functional one as `LOWER`.
        @test occursin("Models.UniqueConstraint(fields = (\"nickname\",), name = \"uniq_nickname_enabled\", " *
                       "condition = \"enabled\")", generated)
        @test occursin("Models.UniqueConstraint(expressions = (\"LOWER(nickname)\",), " *
                       "name = \"uniq_nickname_lower\")", generated)

        # The rejected forms never become constraints. `licence_no` is the column both of them cover, so a
        # single-field UniqueConstraint over it is the signature of either leaking through — as an
        # unconditional rule, which would reject rows the live database accepts.
        @test !occursin("Models.UniqueConstraint(fields = (\"licence_no\",)", generated)

        # ...and each rejection says which argument it could not express.
        @test occursin("its `condition=` is not translated", generated)
        @test occursin("`deferrable=` changes what the index means", generated)
        # #742/#768: a `regex` lookup is outside the translated set, so this CheckConstraint stays a
        # stub — the marker says why, names the PormG type, and carries the constraint's name over.
        @test occursin("CheckConstraint was not translated to SQL (`licence_no__regex` is not a field of this " *
                       "model with one of the lookups", generated)
        @test occursin("declare it as Models.CheckConstraint(condition = \"<SQL>\", " *
                       "name = \"chk_licence_digits\")", generated)

        # Rejection is PER CONSTRAINT. Three dropped and three kept, on one model — the
        # assertion above proves the survivor, this one proves the other three did not take it with
        # them, which is exactly what the coarse try/catch this replaces used to do.
        # Scoped to Engineer's own markers: other models in the fixture report dropped
        # `unique_together` groups with the same wording, and a file-wide count would silently
        # stop measuring this model the moment one of those changed.
        @test count("a constraint on 'Engineer' was dropped", generated) == 3
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: CheckConstraint Q(...) → SQL, case by case (#768)
# The translator is a whitelist: each admitted shape must produce exactly this
# SQL over the PHYSICAL columns, and each shape outside it must come back as a
# reason — never as a guessed condition. A mistranslated CHECK is a schema that
# silently accepts or refuses the wrong rows, so the refusals matter as much.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer translates simple CheckConstraint conditions, and refuses the rest (#768)" begin
    translate = PormG.Migrations._translate_django_check
    # The fields as the importer has them when Meta is read: FK keys already carry `_id`.
    fields = Dict{Symbol, Any}(
        :days       => Models.IntegerField(),
        :cap     => Models.IntegerField(db_column = "cap_days"),
        :memo       => Models.FloatField(),
        :variety       => Models.CharField(max_length = 20),
        :approved => Models.BooleanField(),
        :user       => Models.IntegerField(null = true),
        :start_date     => Models.DateField(),
        :end_date        => Models.DateField(),
        :engineer_id => Models.ForeignKey("Engineer", null = true),
        :crews    => Models.ManyToManyField("Crew"),
    )
    ck(body) = "models.CheckConstraint($(body), name=\"ck\")"

    # Admitted: element → the exact condition. A column is written bare where it is a plain lower-case name
    # no engine reserves (#1368: a double-quoted name is a string on MySQL), double-quoted otherwise.
    translated = [
        ck("check=Q(days__gte=0)")                       => "days >= 0",
        ck("check=Q(days__gt=0, days__lt=10)")           => "days > 0 AND days < 10",
        # `db_column` is what the CHECK names, not the Django field.
        ck("check=Q(days__lte=F(\"cap\"))")           => "days <= cap_days",
        ck("condition=models.Q(days__gte=models.F('cap'))") => "days >= cap_days",
        ck("check=Q(variety=\"caution\")")                   => "variety = 'caution'",
        # Quotes are doubled, so a value cannot close the literal and add SQL of its own.
        ck("check=Q(variety__exact=\"d'arc\")")             => "variety = 'd''arc'",
        ck("check=Q(variety=\"x') OR (1=1\")")              => "variety = 'x'') OR (1=1'",
        ck("check=Q(variety=\"a--b\")")                     => "variety = 'a--b'",
        ck("check=Q(variety__in=(\"a\", \"b\"))")           => "variety IN ('a', 'b')",
        ck("check=Q(days__in=[1, 2, 3])")                => "days IN (1, 2, 3)",
        ck("check=Q(approved=True)")                   => "approved",
        # The FK's Django name and its `_id` name both resolve to the `_id` column.
        ck("check=Q(engineer__isnull=False)")            => "engineer_id IS NOT NULL",
        ck("check=Q(engineer_id=None)")                  => "engineer_id IS NULL",
        ck("check=Q(days__range=(1, 365))")              => "days BETWEEN 1 AND 365",
        ck("check=Q(memo__gte=-1.5)")                    => "memo >= -1.5",
        # A reserved word keeps its quotes: bare `user` is CURRENT_USER on PostgreSQL.
        ck("check=Q(user__gt=0)")                        => "\"user\" > 0",
        # Python precedence: `~` binds tighter than `&`, `&` tighter than `|`.
        ck("check=Q(days=1) | Q(days=2) & ~Q(approved=True)") =>
            "days = 1 OR (days = 2 AND NOT (approved))",
        ck("check=(Q(days=1) | Q(days=2)) & Q(approved=True)") =>
            "(days = 1 OR days = 2) AND approved",
        ck("check=Q(Q(days=1) | Q(days=2), approved=False)") =>
            "(days = 1 OR days = 2) AND NOT approved",
        # A BETWEEN beside another AND is parenthesised, so its own AND cannot be misread.
        ck("check=Q(days__range=(0, 10), approved=True)") =>
            "(days BETWEEN 0 AND 10) AND approved",
        # An integral float is the integer Django's `int()` makes of it; an integer column may meet a
        # float column through F().
        ck("check=Q(days=1.0)")                          => "days = 1.0",
        ck("check=Q(days__lte=F(\"memo\"))")             => "days <= memo",
        # The trailing comma is what makes a one-element tuple.
        ck("check=Q(variety__in=(\"caution\",))")            => "variety IN ('caution')",
        # The escapes PormG decodes as Python does.
        ck("check=Q(variety='d\\'arc')")                    => "variety = 'd''arc'",
    ]
    for (element, condition) in translated
        c = translate(element, fields)
        @test c isa Models.CheckConstraint
        c isa Models.CheckConstraint && @test (c.condition, c.name) == (condition, "ck")
    end

    # Refused: element → a fragment of the reason. Each is a CHECK whose SQL would not mean what
    # Django's does on both engines, or a shape the grammar does not read at all.
    refused = [
        ck("check=Q(variety__regex=r\"^a\")")             => "`variety__regex` is not a field of this model",
        ck("check=Q(engineer__full_name=\"x\")")            => "`engineer__full_name` is not a field of this model",
        ck("check=Q(bogus_field=1)")                          => "field `bogus_field` matches no imported field",
        ck("check=Q(crews__isnull=True)")            => "ManyToManyField",
        ck("check=Q(pk__gt=0)")                        => "`pk` is not resolved",
        # Collation differs between the engines, so text is never ordered.
        ck("check=Q(variety__gt=\"a\")")                  => "ordering comparison",
        # Dates are not a family: SQLite stores them in more than one representation.
        ck("check=Q(end_date__gte=F(\"start_date\"))")          => "ordering comparison",
        ck("check=Q(start_date=\"2020-01-01\")")           => "cannot be compared to exactly",
        ck("check=Q(days=\"5\")")                      => "cannot be compared to exactly",
        ck("check=Q(days__lte=F(\"cap\") + 1)")     => "is not a literal or a plain F() reference",
        ck("check=Q(days__gte=0) ^ Q(days__lte=3)")    => "is not part of a Q() expression",
        ck("check=Q()")                                => "an empty Q() matches every row",
        ck("check=Q(days__isnull=1)")                  => "takes True or False",
        ck("check=Q(days__in=[1, None])")              => "holds a None or an F()",
        ck("check=Q(days__range=(1, 2, 3))")           => "takes exactly two bounds",
        ck("check=Q(variety=\"a\\nb\")")                  => "control character",
        ck("check=Q(_negated=True)")                   => "is a Q() option",
        ck("check=Lower(\"variety\")")                    => "is not a Q() expression",
        ck("check=Q(days__gte=0), deferrable=Deferrable.DEFERRED") => "`deferrable=` is not translated",
        ck("check=Q(days__gte=0), condition=Q(days__lte=9)") => "both `check=` and `condition=`",
        "models.CheckConstraint(Q(days__gte=0), name=\"ck\")" => "positional argument",
        "models.CheckConstraint(check=Q(days__gte=0), name=f\"ck_{x}\")" => "not a string literal",
        "models.CheckConstraint(check=Q(days__gte=0), name=\"%(class)s_days\")" => "%(…)s placeholder",
        # Django runs `int()` (and `math.ceil` for gte/lt) on a value for an integer field, so a
        # fractional literal there means a different bound than the one written.
        ck("check=Q(days=1.5)")                        => "cannot be compared to exactly",
        ck("check=Q(days__gt=-1.5)")                   => "an integer field takes integral literals",
        ck("check=Q(days__range=(1.5, 2.5))")          => "integral bounds on an integer field",
        ck("check=Q(days__in=[1, 1.5])")               => "mixes a value with a field",
        # `\x41` is "A" in Python; left undecoded it would compare against the four characters `\x41`.
        ck("check=Q(variety='\\x41')")                    => "escape sequence PormG does not decode",
        ck("check=Q(variety='\\u00e9')")                  => "escape sequence PormG does not decode",
        # `("abc")` is the string, which Django's `in` iterates character by character.
        ck("check=Q(variety__in=(\"abc\"))")              => "a parenthesised value, not a tuple",
        # `_1` is a Python NAME — a constant the importer cannot see — not the number 1.
        ck("check=Q(days=_1)")                         => "is not a literal or a plain F() reference",
        # Out of Float64 range: `tryparse` refuses it, so it never becomes the bare word `Inf`.
        ck("check=Q(memo__lt=1e999)")                  => "is not a number literal",
        # Pathological nesting is a stub, never a StackOverflowError that aborts the import.
        ck("check=" * "(" ^ 5000 * "Q(days=1)" * ")" ^ 5000) => "nested more than",
        ck("check=" * "~" ^ 5000 * "Q(days=1)")        => "nested more than",
    ]
    # The bound is on NESTING, not size: many siblings at one level are an ordinary condition.
    wide = translate(ck("check=" * join(fill("~Q(days=1)", 150), " | ")), fields)
    @test wide isa Models.CheckConstraint
    for (element, why) in refused
        r = translate(element, fields)
        @test r isa String
        r isa String && @test occursin(why, r)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: a translated CHECK's violation_error_message is reported, and only if it lands (#768)
# The message is Python-side only, so the CHECK is imported without it and a marker says so. A CHECK
# that is then refused — here its name is already a UniqueConstraint's — is reported as dropped and
# must not also be reported as imported.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reports a dropped violation_error_message only for a CHECK that lands (#768)" begin
    source = """
from django.db import models
from django.db.models import Q

class Circuit_lap(models.Model):
    serial = models.IntegerField()
    lap_ms = models.IntegerField()

    class Meta:
        constraints = [
            models.UniqueConstraint(fields=["serial"], name="circuit_lap_serial"),
            models.CheckConstraint(check=Q(lap_ms__gt=0), name="circuit_lap_ms",
                                   violation_error_message="lap_ms must be positive"),
            models.CheckConstraint(check=Q(serial__gte=1), name="circuit_lap_serial",
                                   violation_error_message="taken name"),
        ]
"""
    generated, config_key, db_dir_existed = import_django_source(source; output_file = "django_768_violation_unit.jl")
    try
        @test occursin("Models.CheckConstraint(condition = \"lap_ms > 0\", name = \"circuit_lap_ms\")", generated)
        @test occursin("# PormG: CheckConstraint 'circuit_lap_ms' on 'Circuit_lap' was imported without its " *
                       "violation_error_message", generated)
        # The second CHECK reuses the UniqueConstraint's name: dropped, and never called imported.
        @test occursin("Duplicate constraint name 'circuit_lap_serial'", generated)
        @test !occursin("CheckConstraint 'circuit_lap_serial' on 'Circuit_lap' was imported", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: translated CheckConstraints round-trip and are enforced (#768)
# Penalty's four simple CHECKs land in `constraints = [...]` and its date
# comparison stays a stub. The generated module is loaded, and the conditions it
# carries are applied to a real SQLite table and asked which rows they admit —
# the answer comes from the database, not from the strings this file expects.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer round-trips translated CheckConstraints, and the database enforces them (#768)" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    output_file = "django_meta_checks_768_unit.jl"
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(fixture; output_file = output_file)

    try
        generated = read(generated_path, String)

        # The four translated CHECKs, in declaration order, as ONE list on the model.
        @test occursin(
            "constraints = [" *
            "Models.CheckConstraint(condition = \"days >= 0 AND days <= cap_days\", name = \"ck_pen_days\"), " *
            "Models.CheckConstraint(condition = \"variety IN ('caution', 'reprimand', 'driver''s choice') OR NOT approved\", name = \"ck_pen_kind\"), " *
            "Models.CheckConstraint(condition = \"NOT (engineer_id IS NULL) OR NOT approved\", name = \"ck_pen_engineer\"), " *
            "Models.CheckConstraint(condition = \"cap_days BETWEEN 1 AND 365\", name = \"ck_pen_cap\")]",
            generated,
        )

        # The date comparison is the one stub on this model, with its reason.
        @test count("a constraint on 'Penalty' was dropped", generated) == 1
        @test occursin("(`end_date__gte=` is an ordering comparison, translated over number fields only)", generated)

        # Load the module and read the CHECKs off the live model.
        sandbox = Module()
        Core.eval(sandbox, Meta.parse(generated))
        penalty = Core.eval(sandbox, :(django_meta_checks_768_unit.Penalty))
        checks = Models.declared_check_constraints(penalty)
        @test [c.name for c in checks] == ["ck_pen_days", "ck_pen_kind", "ck_pen_engineer", "ck_pen_cap"]

        # Apply them to a table with Penalty's physical columns. The FK is a plain integer here:
        # what is under test is the CHECK text, and Engineer's PostgreSQL-only GIN index would stop a
        # SQLite plan for the whole fixture.
        table = Models.Model("penalty";
            id = Models.IDField(), engineer_id = Models.IntegerField(null = true),
            days = Models.IntegerField(), cap = Models.IntegerField(db_column = "cap_days"),
            variety = Models.CharField(max_length = 20), approved = Models.BooleanField(),
            constraints = checks)
        mktempdir() do dir
            pool = SQLiteConnectionPool(joinpath(dir, "checks_768.sqlite"); pool_size = 1)
            try
                schema = Dict{Symbol, Dict{Symbol, Union{Bool, PormG.PormGModel}}}(
                    :penalty => Dict{Symbol, Union{Bool, PormG.PormGModel}}(:model => table, :exist => false))
                settings = PormG.Configuration.Settings(); settings.change_db = true
                plan = PormG.Migrations.get_migration_plan(PormG.Migrations.LiveTable[], schema, pool, settings; interactive = false)
                ordered, _ = PormG.Migrations._order_statements(collect(values(plan)))
                for sql in ordered, stmt in split(sql, ";")
                    isempty(strip(stmt)) || PormG.ConnectionPool.fetch(pool, strip(stmt) * ";")
                end

                # Which CHECK refuses the row? "" when it goes in. Asked of the database, then cleaned
                # up. The error must NAME the constraint, so an unrelated SQL error cannot pass for a
                # rejection.
                function refused_by(engineer, days, cap, variety, approved)
                    msg = try
                        PormG.ConnectionPool.fetch(pool,
                            "INSERT INTO penalty (engineer_id, days, cap_days, variety, approved) VALUES (?, ?, ?, ?, ?);",
                            Any[engineer, days, cap, variety, approved])
                        ""
                    catch e
                        sprint(showerror, e)
                    end
                    PormG.ConnectionPool.fetch(pool, "DELETE FROM penalty;")
                    return msg
                end
                rejects(name, row...) = occursin("CHECK constraint failed: $(name)", refused_by(row...))

                @test refused_by(7, 5, 10, "caution", true) == ""                 # every CHECK holds
                @test refused_by(7, 5, 10, "driver's choice", true) == ""     # the doubled quote matched the value
                @test rejects("ck_pen_days", 7, -1, 10, "caution", true)        # days >= 0
                @test rejects("ck_pen_days", 7, 11, 10, "caution", true)        # days <= cap_days (the F())
                @test rejects("ck_pen_kind", 7, 5, 10, "spare", true)          # variety IN (...) OR NOT approved
                @test refused_by(7, 5, 10, "spare", false) == ""                 # ...the OR's other arm
                @test rejects("ck_pen_engineer", missing, 5, 10, "caution", true)  # NOT (engineer_id IS NULL) OR ...
                @test refused_by(missing, 5, 10, "caution", false) == ""
                @test rejects("ck_pen_cap", 7, 0, 0, "caution", true)        # cap_days BETWEEN 1 AND 365
                @test rejects("ck_pen_cap", 7, 5, 366, "caution", true)
                @test refused_by(7, 5, 365, "caution", true) == ""
            finally
                close_pool!(pool)
            end
        end
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: abstract bases merge into their children (#341)
# `class Enrolment(Audited):` matched neither literal base list before this, so
# the model was not imported at all and nothing said so. The base itself must
# emit no table — Django never created one for it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer merges abstract base fields into concrete children" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_meta_abstract_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # The abstract base emits no TABLE. It is named in the file — in the marker explaining that
        # its `db_table` is not inherited — so the assertion is on the declaration, not the word.
        @test !occursin(r"(const )?Audited(::Models\.ModelType)? = Models\.Model\(", generated)
        @test !occursin("Models.Model(\"audited\"", generated)

        # Its columns reach EVERY child — Enrolment, Occurrence and DocstringOnly. A count rather than
        # three `occursin`s, so a merge that fires for only some of them fails here.
        @test count("created_on = Models.DateTimeField(auto_now_add=true)", generated) == 3

        # The CHILD's redeclaration wins. This pair proves merge ORDER, not merely that a merge
        # happened: Enrolment redeclares `source_tag` at max_length=32 over the base's 8, Occurrence
        # does not redeclare it and keeps 8. Reversing the concatenation order flips both.
        @test occursin("source_tag = Models.CharField(max_length=32, default=\"enrolment\")", generated)
        @test occursin("source_tag = Models.CharField(max_length=8, default=\"base\")", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: an abstract base's Meta reaches only a child with no Meta
# Django installs an abstract base's Meta on a child that declares none of its
# own. Both halves matter, so the fixture pairs a child that declares Meta with
# one that does not, and the same `unique_together` must reach exactly one.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer inherits an abstract base's Meta only when the child declares none" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_meta_inherit_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # Occurrence declares no Meta, so the base's unique_together applies to it...
        @test occursin(
            "constraints = [Models.UniqueConstraint(fields = (\"created_on\", \"source_tag\",))]",
            generated,
        )
        # ...exactly once. Enrolment declares its own Meta, so Django does NOT install the base's.
        # The count is what discriminates "inherited by the right child" from "inherited by all".
        @test count("UniqueConstraint(fields = (\"created_on\", \"source_tag\",))", generated) == 1

        # `db_table` is deliberately NOT inherited even though Django inherits it: otherwise every
        # child of one abstract base would point at a single table. `Audited` declares
        # `db_table = "aud_base"` precisely so this assertion has something that could fail —
        # without it on the base, no implementation could ever put one on the child.
        @test !occursin(r"\n(const )?Occurrence(::Models\.ModelType)? = Models\.Model\(db_table", generated)
        @test !occursin("aud_base", generated)
        # ...and the refusal is REPORTED, not silent — otherwise a reader sees a model addressing a
        # different table from the one Django would have given it, with nothing to explain why.
        @test occursin("abstract base 'Audited' declares Meta.db_table — NOT inherited", generated)

        # ...and it is reported for exactly the base Django would have inherited from, not for every
        # ancestor. In the three-level chain RootConfig -> MidConfig -> LeafConfig, `LeafConfig`
        # inherits `MidConfig`'s Meta (the nearest with a Meta block), which declares no db_table —
        # so `RootConfig`'s must NOT be reported against it, and `MidConfig`'s ordering must be.
        @test !occursin("abstract base 'RootConfig' declares Meta.db_table", generated)
        @test occursin("Meta.ordering on 'LeafConfig'", generated)
        @test occursin("\nLeafConfig::Models.ModelType = Models.Model(", generated)

        # A `class Meta:` carrying ONLY a docstring is still a declaration, so Django inherits
        # nothing past it. Gating on the parsed OPTIONS instead of on the block would hand
        # `DocstringOnly` the base's unique_together and the withheld-db_table marker; gating on the
        # block — which is what the code does — gives it neither.
        # The `== 1` count above already covers the constraint half: DocstringOnly is a third child of
        # Audited, so inheriting past its docstring-only Meta would make it 2.
        @test occursin("\nDocstringOnly::Models.ModelType = Models.Model(", generated)
        @test !occursin("abstract base 'Audited' declares Meta.db_table — NOT inherited by 'DocstringOnly'", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: multi-table inheritance and proxies emit no table (#341)
# Django gives an MTI child its own table keyed by a `<parent>_ptr_id` one-to-one;
# a proxy gets no table at all. PormG can express neither, and any table emitted
# for them would contradict the live schema — so the omission is recorded in the
# generated file rather than left to a console warning nobody re-reads.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer refuses multi-table inheritance and proxy models" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_meta_mti_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # Neither child is declared...
        @test !occursin(r"(const )?SeasonTicket(::Models\.ModelType)? = Models\.Model\(", generated)
        @test !occursin(r"(const )?ActiveEngineer(::Models\.ModelType)? = Models\.Model\(", generated)
        # ...nor do the MTI child's own fields leak into any other model.
        @test !occursin("discount", generated)

        # The parents still import — refusing the child must not cost the parent.
        @test occursin("\nTicket::Models.ModelType = Models.Model(", generated)
        @test occursin("\nEngineer::Models.ModelType = Models.Model(", generated)

        # The generated file states each omission and its reason. ActiveEngineer doubles as the
        # check that `proxy = True` is read BEFORE the inheritance kind is decided: its base is
        # concrete, which is otherwise exactly the multi-table-inheritance shape.
        @test occursin("# PormG: model 'SeasonTicket' inherits the concrete model 'Ticket'", generated)
        @test occursin("# PormG: model 'ActiveEngineer' is a Django proxy", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: an unresolvable base degrades, it does not delete (#341)
# A base living in another app cannot be merged from one file. Skipping the model
# would re-create the exact bug this issue closes, so it is imported with its own
# fields and a marker naming what is absent. #346 resolves these by importing the
# defining app alongside this one.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer imports a model whose base is defined in another file" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_meta_unresolved_unit.jl",
    )

    try
        generated = read(generated_path, String)

        @test occursin("\nRaceReport::Models.ModelType = Models.Model(", generated)
        @test occursin("caption = Models.CharField(max_length=80)", generated)
        @test occursin("# PormG: model 'RaceReport' inherits 'TimeStampedModel'", generated)

        # The other half of the rule: an unresolvable base with NO field declarations in the body
        # is a form/serializer/manager, not a model. Without that gate every such class in a real
        # models.py would import as a table.
        @test !occursin("RaceReportForm", generated)

        # A ModelSerializer does declare field-shaped members, so the field gate alone lets it
        # through. `Meta.model` is what keeps it out — the signature of a class that describes a
        # model, which Django's ModelBase rejects on a real one.
        @test !occursin("EngineerSerializer", generated)

        # A PLAIN form and a PLAIN serializer have no `Meta.model` at all, so that rule cannot help
        # here — the NAMESPACE does. `forms.CharField` and `models.CharField` differ by nothing
        # else, and accepting any field-shaped call turned both of these into `id`-only tables that
        # would reach makemigrations as real CREATE TABLEs. Silent junk in the schema is the mirror
        # of silent loss, and the worse of the two.
        @test !occursin("ContactForm", generated)
        @test !occursin("RaceReportSerializer", generated)

        # ...and the two guards are not redundant. `EngineerAdminForm` carries a genuine
        # `models.CharField(...)`, so the namespace rule sees a real model field and cannot help —
        # `Meta.model` is the only thing keeping the form out of the schema.
        @test !occursin("EngineerAdminForm", generated)

        # The unresolved-base walk climbs the ABSTRACT chain. `Shipment` inherits the abstract
        # `Tracked`, whose own base is the one missing — and `Tracked` emits nothing, so
        # without the walk its gap would reach the file with no marker anywhere.
        @test occursin("\nShipment::Models.ModelType = Models.Model(", generated)
        @test occursin("tracking_no = Models.CharField(max_length=20)", generated)
        @test occursin("# PormG: model 'Shipment' inherits 'TimeStampedModel'", generated)

        # A module-level enum is skipped in silence. Note this is carried by the field gate above,
        # not by `_NON_MODEL_BASES` — a TextChoices declares no field-shaped members either way.
        # The blacklist's own coverage comes from `PlainHelper(object)`, which DOES declare a field.
        @test !occursin(r"(const )?Source(::Models\.ModelType)? = Models\.Model\(", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: a plain mixin beside a model root does not delete the model
# `class CrewBase(models.Model, ExportMixin)` is ordinary Django. Classifying on
# the non-model base first dropped the whole model in SILENCE — the very shape
# #341 exists to close, and one the code's own comments claimed to support.
# Django collects fields only from bases that are themselves models, so the
# mixin correctly contributes no columns.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer keeps a model that mixes a model root with a plain mixin" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_meta_mixin_unit.jl",
    )

    try
        generated = read(generated_path, String)

        @test occursin("\nCrewBase::Models.ModelType = Models.Model(", generated)
        @test occursin("crew = Models.CharField(max_length=40)", generated)

        # ...and the same for a BLACKLISTED base rather than an in-file helper. `object` must come
        # last in a Python base list, so `class Absence(models.Model, object)` is the only legal
        # ordering — and it is asserted separately because the two exclusions are separate flags:
        # fixing one and leaving the other still deletes the model in silence.
        @test occursin("\nAbsence::Models.ModelType = Models.Model(", generated)
        @test occursin("absence_cause = Models.CharField(max_length=30)", generated)

        # The mixin itself is not a table, and contributes nothing — matching Django, which only
        # collects fields from bases that carry `_meta`.
        @test !occursin(r"(const )?ExportMixin(::Models\.ModelType)? = Models\.Model\(", generated)
        @test !occursin("to_csv", generated)

        # A class this file DEFINES outranks the non-model name list. `Manager` is a perfectly good
        # model name — in an HR schema a manager is a person — and matching that list against the
        # raw base list made the class invisible as a base, so `SeniorManager` resolved no parent
        # and was dropped in silence. It is multi-table inheritance, and must be reported as such.
        @test occursin("\nManager::Models.ModelType = Models.Model(", generated)
        @test occursin("# PormG: model 'SeniorManager' inherits the concrete model 'Manager'", generated)

        # A duplicated class name is pathological Python, and reporting it is conditional on what is
        # actually at stake. Helper-first / model-second loses a TABLE — and classification is
        # memoized by name from the first definition, so only the duplicate's own field declarations
        # reveal it.
        @test occursin("# PormG: 'Duplicated' is declared more than once", generated)
        # ...while two helpers under one name lose nothing that reaches the schema, so a comment
        # about a QuerySet in a module that never mentions it would be pure noise.
        @test !occursin("NoiseOnly", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: a directly-imported field type still counts as a field (#341)
# `from django.db.models import CharField` then `caption = CharField(...)` is
# ordinary Django. Gating "is this a model?" on the dotted `models.X(...)`
# spelling alone made such a class vanish with no warning — while #340's own
# reporter already recognised the bare form. The gate and the reporter must
# agree, or the gate wins and the model disappears.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer recognises a directly-imported field type" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_meta_bare_field_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # The model survives...
        @test occursin("\nSeasonEntry::Models.ModelType = Models.Model(", generated)
        # ...and the field it could not read is named in the file, not merely warned about.
        @test occursin("field 'season_tag' on 'SeasonEntry'", generated)
        @test occursin("is a field-shaped call the importer cannot read", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: unique_together loses nothing in silence (#341)
# Three paths used to drop a composite key with neither a warn nor a marker,
# while the SAME shapes on `Meta.constraints` were always reported. The
# asymmetry is the bug: a reader of the generated file could not tell a model
# with no composite key from one whose key was thrown away.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reports every unique_together it cannot recover" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_meta_ut_reported_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # (a) the value is a NAME, not a literal — nothing to parse.
        @test occursin("Meta.unique_together on 'Entry' is not a tuple or list literal", generated)
        # (b) a member matches no imported field.
        @test occursin("field 'no_such_field' matches no imported field", generated)
        # (c) an entry in a grouped list is not itself a group...
        @test occursin("a unique_together entry on 'GridSlot' is not a field group", generated)
        # ...and the well-formed group beside it still survives, so (c) is a targeted drop rather
        # than the whole option being abandoned.
        @test occursin("Models.UniqueConstraint(fields = (\"slot_row\", \"serial\",))", generated)

        # All three models are still imported — reporting is not refusing.
        @test occursin("\nEntry::Models.ModelType = Models.Model(", generated)
        @test occursin("\nStint::Models.ModelType = Models.Model(", generated)
        @test occursin("\nGridSlot::Models.ModelType = Models.Model(", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: Meta options with no PormG equivalent are reported (#341)
# Every option the importer cannot honor is named in the generated file with its
# reason. A dropped option that only ever appeared in a console warning is the
# silent loss this issue exists to remove — one level up from #340's fields.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reports Meta options it cannot honor" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    config_key, db_dir_existed = temp_import_config!()
    output_file = "django_meta_dropped_options_unit.jl"

    try
        # The option name is STRUCTURED metadata on the warning, not text inside the message, so a
        # message-only matcher would silently stop discriminating.
        logs, _ = Test.collect_test_logs() do
            import_models_from_django(
                fixture; db = config_key, file = output_file, force_replace = true,
            )
        end
        dropped = [get(Dict(r.kwargs), :option, nothing) for r in logs
                   if r.level == Logging.Warn && occursin("Meta option", string(r.message))]

        @test "ordering" in dropped
        # An UNRECOGNISED key is reported too: it is a typo or a Django option this importer has
        # not met, and passing over either quietly is how a real option gets lost.
        @test "no_such_option" in dropped

        # Options the importer consumes itself are never reported as dropped. Asserted one by one
        # because a blanket "report everything" regression passes the two assertions above.
        @test !("db_table" in dropped)
        @test !("abstract" in dropped)
        @test !("constraints" in dropped)
        @test !("unique_together" in dropped)
        @test !("proxy" in dropped)
        # #347 moved these two from "no PormG equivalent" to consumed. The whole-option report is
        # what a regression would restore, and it would be a REGRESSION now: reporting the option
        # as dropped while also importing it is worse than either alone.
        @test !("indexes" in dropped)
        @test !("index_together" in dropped)

        generated = read(joinpath(config_key, output_file), String)
        @test occursin("# PormG: Meta.no_such_option on 'Legacy' is not recognised", generated)
        # The whole-option marker is gone; per-ENTRY markers took its place, one per index the
        # importer refuses. Since #29 the descending and GinIndex entries translate, and since #29
        # part 2 the functional and the partial one do too — so the fixture's indexes drop none.
        @test !occursin("Meta.indexes on 'Engineer' — dropped", generated)
        @test count("an index on 'Engineer' was dropped", generated) == 0
        @test occursin("Models.Index(expressions = (\"LOWER(nickname)\",), name = \"idx_nickname_lower\")", generated)
        @test occursin("Models.Index(fields = (\"licence_no\", \"enabled\",), name = \"idx_enabled\", condition = \"enabled\")", generated)
        @test occursin("Models.Index(fields = (\"-licence_no\", \"nickname\",), name = \"idx_engineer_licence_desc\")", generated)
        @test occursin("Models.Index(fields = (\"licence_no\", \"nickname\",), name = \"gin_engineer\", method = \"gin\")", generated)
        # And what it CAN express reached the model: the composite index, plus the single-column
        # entry translated to `db_index` on the field rather than a one-field Index.
        @test occursin("Models.Index(fields = (\"licence_no\", \"crew_ref_id\",), name = \"idx_engineer_licence_crew\")", generated)
        @test occursin("Models.Index(fields = (\"nickname\", \"enabled\",))", generated)   # index_together
        @test occursin("nickname = Models.CharField(max_length=30, db_index=true)", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: the generated Meta output is loadable Julia (#341)
# Everything above is downstream of this. `db_table=` and `constraints=` are
# emitted as kwargs on Models.Model, and `_apply_unique_constraints!` rejects a
# constraint naming a field the model does not carry — so a file that renders but
# does not evaluate is the failure that actually reaches a user.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer emits a Meta-carrying module that evaluates" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_meta_forms.txt")
    output_file = "django_meta_evaluates_unit.jl"
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = output_file,
    )

    try
        sandbox = Module()
        Core.eval(sandbox, Meta.parse(read(generated_path, String)))
        # Each binding is read back through `Core.eval` rather than `getfield`: the module was
        # defined during this call, so its bindings are newer than this frame's world age and a
        # direct `getfield` raises UndefVarError.
        modelof(sym) = Core.eval(sandbox, :(django_meta_evaluates_unit.$sym))
        # Register the module as `@import_models` would. The importer omits a positional name the
        # binding derives (#1043), so the logical name exists only once `set_models` has filled it.
        Base.invokelatest(Models.set_models, Core.eval(sandbox, :django_meta_evaluates_unit), config_key)

        # `db_table` survives the round trip as the PHYSICAL table while the logical name stays
        # lowercase. Reloading is where a wrong kwarg actually bites — rendering it is not enough.
        enrolment = modelof(:Enrolment)
        @test PormG.model_table_name(enrolment) == "f1_enrolment_legacy"
        @test enrolment.name == "enrolment"

        # ...and so do the constraints, including the FK `_id` resolution and the Django name.
        rc = modelof(:Engineer).cache.unique_constraints
        @test length(rc) == 3                                   # #934: the partial and functional ones too
        @test rc[1].fields == ["licence_no", "crew_ref_id"]
        @test rc[1].name == "uniq_engineer_licence_crew"
        @test (rc[2].fields, rc[2].condition) == (["nickname"], "enabled")
        @test rc[3].expressions == ["LOWER(nickname)"]

        # A model declaring no db_table must not have acquired one on the way through.
        # (#345 note: this fixture imports with NO prefix — `temp_import_config!` defaults to
        # `django_prefix = nothing`. Under a prefix every model legitimately gains a db_table, which
        # is what the prefixed round-trip below asserts instead.)
        @test !PormG.model_has_db_table(modelof(:Crew))
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#345): the PREFIXED generated module is loadable Julia
# The sharpest test of the change: rendering the right string proves nothing if
# the file does not load, or if the reloaded model addresses a different table
# than the one Django owns. This evaluates the generated module and reads the
# physical table, the logical name and the binding back off the live objects.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer emits a loadable prefixed module (#345)" begin
    source = """
from django.db import models

class Pit_lane(models.Model):
    full_name = models.CharField(max_length=50)

class Enrolment(models.Model):
    ref_code = models.CharField(max_length=10)

    class Meta:
        db_table = "f1_enrolment_legacy"
"""
    output_file = "django_345_roundtrip_unit.jl"
    config_key, db_dir_existed = temp_import_config!(django_prefix = "myapp")

    try
        import_models_from_django(source; db = config_key, file = output_file, force_replace = true)

        sandbox = Module()
        Core.eval(sandbox, Meta.parse(read(joinpath(config_key, output_file), String)))
        # Same world-age dance as the testset above.
        modelof(sym) = Core.eval(sandbox, :(django_345_roundtrip_unit.$sym))
        # Registered first, as in the testset above: the logical name is filled by `set_models` (#1043).
        Base.invokelatest(Models.set_models, Core.eval(sandbox, :django_345_roundtrip_unit), config_key)

        # The reloaded model queries Django's real table while its logical name — the thing every
        # accessor and reverse relation is keyed on — stays un-prefixed.
        pit_lane = modelof(:Pit_lane)
        @test PormG.model_table_name(pit_lane) == "myapp_pit_lane"
        @test pit_lane.name == "pit_lane"
        @test PormG.model_has_db_table(pit_lane)

        # Meta.db_table remains absolute after a reload, not just at render time.
        enrolment = modelof(:Enrolment)
        @test PormG.model_table_name(enrolment) == "f1_enrolment_legacy"
        @test enrolment.name == "enrolment"

        # The BINDING is the class name, unchanged by the prefix. Asserted by resolving the exact
        # symbol a consuming app writes — `Myapp_pit_lane` would raise here.
        @test modelof(:Pit_lane) isa PormG.PormGModel
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: TextChoices / IntegerChoices resolve (#342)
# `choices=Status.choices` used to parse to the literal string "Status.choices"
# and `default=Status.DRAFT` to "Status.DRAFT"; CharField then rejected the pair
# and the FieldValidationError killed the ENTIRE import — every other model in
# the file lost to one enum. The enum classes were already parsed into
# `PyClass.nested` by #340; this is the seam that consumes them.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer resolves nested TextChoices" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_choices_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_choices_nested_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # Both kwargs resolve through the enum — the exact shape from the issue.
        @test occursin(
            "status = Models.CharField(max_length=20, default=\"DRAFT\", " *
            "choices=((\"DRAFT\", \"Processing\"), (\"APPLIED\", \"Committed\"), " *
            "(\"IN_PROGRESS\", \"In Progress\")))",
            generated,
        )
        # Neither literal survives anywhere: those are what CharField choked on.
        @test !occursin("Status.choices", generated)
        @test !occursin("Status.DRAFT", generated)

        # An omitted label is derived Django-style: IN_PROGRESS -> "In Progress".
        @test occursin("(\"IN_PROGRESS\", \"In Progress\")", generated)
        # `__empty__` declares Django's blank choice; it is not a member.
        @test !occursin("Not set", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: enum resolution is class-scoped (#342)
# Two models may each nest a `Status` with different members. A flat symbol
# table silently gives both the last one parsed, and the failure is invisible —
# the field still imports, with the wrong enumeration.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer scopes enum lookup to the declaring class" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_choices_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_choices_scope_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # ImportRow.Status, not ImportBatch.Status — the whole point.
        @test occursin(
            "phase = Models.CharField(max_length=20, default=\"OK\", " *
            "choices=((\"OK\", \"Validated\"), (\"REJECTED\", \"Rejected\")))",
            generated,
        )
        # A module-level enum reaches a model that nests one of its own...
        @test occursin(
            "priority = Models.CharField(max_length=2, default=\"1\", " *
            "choices=((\"1\", \"Low\"), (\"2\", \"High\")))",
            generated,
        )
        # ...and a nested enum can be addressed through its owner, as Django allows. This resolves
        # to ImportBatch's members from inside ImportRow, which a class-scoped-only lookup misses.
        @test occursin(
            "reflected = Models.CharField(max_length=20, " *
            "choices=((\"DRAFT\", \"Processing\"), (\"APPLIED\", \"Committed\"), " *
            "(\"IN_PROGRESS\", \"In Progress\")))",
            generated,
        )

        # A DOUBLY-nested enum. Python resolves it as `Cluster.Phase`, so it has to be registered
        # under that dotted path — collecting it under the bare `Phase` finds the enum and then
        # reports it as undefined, because the reference the source actually contains never matches.
        @test occursin(
            "cell = Models.CharField(max_length=2, default=\"a\", " *
            "choices=((\"a\", \"Aa\"), (\"b\", \"Bb\")))",
            generated,
        )
        @test !occursin("`Cluster.Phase`, which this file does not define", generated)

        # ...and the dotted key is the ONLY one a deep enum gets. Registering the bare name too
        # shadows the module scope, because lookup searches the class before `""` — `Shaded`
        # would then silently import `InnerModel.Priority2` where Python binds the module-level one.
        #
        # The numeric members pin the other half: Django stores what a literal MEANS, so `1_000` is
        # 1000 and `0x1F` is 31. Carrying the source spelling declares an enumeration no row can
        # match — and because the default would be wrong identically, validation passes and nothing
        # is reported. A silent wrong value is worse than the reported drop it replaced.
        # The DEFAULT is the non-canonical member on purpose: normalizing only the choices leaves
        # `default="1_000"` agreeing with nothing, and both halves have to go through the same path.
        @test occursin(
            "tier = Models.CharField(max_length=5, default=\"1000\", " *
            "choices=((\"1000\", \"Thousand\"), (\"31\", \"Thirtyone\"), (\"1\", \"One unit\")))",
            generated,
        )
        @test !occursin("1_000", generated)
        @test !occursin("0x1F", generated)
        @test !occursin("(\"F\", \"Back\")", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: every choices degrade is reported, and costs one field (#342)
# The bug is not that some enums cannot be resolved — it is that one of them
# used to cost the whole file. Each degrade names itself in the generated file,
# and a model declared after all of them must still be there.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer degrades unresolvable choices without losing the file" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_choices_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_choices_degrade_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # An enum defined in another module: choices AND default drop together. Dropping only one
        # leaves the survivor carrying the unresolvable literal — which is the original abort.
        # "which this file does not define", not "enum": the same shape catches a module constant
        # (`default=constants.MAX`), and calling that an enumeration in the artifact is a claim the
        # reader has no way to check.
        @test occursin("references `External`, which this file does not define", generated)
        @test occursin("source_tag = Models.CharField(max_length=10)", generated)
        # The literal must never reach the field as a VALUE. Both names do appear in the file now —
        # inside markers naming what was dropped — so the assertion is on the declaration form,
        # which is what it always meant.
        @test !occursin("default=\"External.ACTIVE\"", generated)
        @test !occursin("\"External.choices\"", generated)

        # When only the DEFAULT is unresolvable, the resolvable `choices` stays. A blanket
        # "drop both" is tidier to write and throws away what the source did give us — this is the
        # assertion that keeps it honest.
        @test occursin(
            "partly = Models.CharField(max_length=10, " *
            "choices=((\"1\", \"Low\"), (\"2\", \"High\")))",
            generated,
        )
        @test occursin("`default` dropped", generated)

        # `.values` is a list of values, not (value, label) pairs.
        @test occursin("uses `Priority.values`", generated)
        @test occursin("listing_only = Models.CharField(max_length=10)", generated)

        # A member that does not exist on the enum.
        @test occursin("`Priority.MISSING`, which is not a member", generated)
        @test occursin("ghost = Models.CharField(max_length=10)", generated)

        # Only CharField has a choices slot. `_common_kwargs` would warn anonymously
        # ("Unexpected parameter for TextField", a schema-neutral keyword since #1333); this names
        # the field and class.
        @test occursin("TextField has no choices slot in PormG", generated)
        @test occursin("body_text = Models.TextField()", generated)

        # ...and the model declared AFTER all of them is still here. This is the assertion that
        # actually pins the issue: one bad enum must cost one field's metadata, not the file.
        @test occursin("\nLater::Models.ModelType = Models.Model(", generated)
        # Every model in the fixture reaches the file. A count rather than nine `occursin`s, so a
        # regression that loses one anywhere in the middle fails here.
        # Bump this when the fixture gains a model — that maintenance is the price of catching a
        # model that silently disappears from the middle of the file.
        @test count("Models.Model(", generated) == 14
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: the construction-time safety net (#342)
# `choices=Priority.choices, default="NOPE"` — both kwargs resolve perfectly
# well and the PAIR is invalid. Nothing in parse_field_args can see that; only
# CharField's own validation can, and before #342 it aborted the whole import.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer recovers from a rejected choices/default pair" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_choices_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_choices_safetynet_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # The field survives without its enumeration...
        @test occursin("coupled = Models.CharField(max_length=10)", generated)
        # ...and says why, naming ONLY the kwargs that were actually present and quoting the
        # validation that rejected them. The blanket wording claimed "the enumeration is not
        # enforced" on fields that had no enumeration — an over-long `default` on a plain CharField
        # recovers through this same path.
        @test occursin("`choices` and `default` rejected and dropped", generated)
        @test occursin("The default value must be one of the choices", generated)
        # The bad default never reaches the output.
        @test !occursin("\"NOPE\"", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: inline choice values carry no quote characters (#342)
# `parse_value` stored a Django ("UP", "Upload") as the four-character string
# `"UP"` — quote marks kept as part of the value. Metadata-only, so nothing
# downstream broke, but enum resolution produces the clean form and one model
# would otherwise have carried two spellings of the same concept.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer strips quotes from inline choice values" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_choices_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_choices_quotes_unit.jl",
    )

    try
        generated = read(generated_path, String)

        @test occursin(
            "conduit = Models.CharField(max_length=2, default=\"UP\", " *
            "choices=((\"UP\", \"Upload\"), (\"GS\", \"Sheets\")))",
            generated,
        )
        # The old shape, spelled out so the assertion cannot pass by accident: the value used to be
        # the four-character string including its quote marks.
        @test !occursin("\\\"UP\\\"", generated)

        # ...and a LIST container gets the same treatment. It used to bypass the importer's
        # parse_choices entirely (which only handled `(...)`) and be re-parsed much later by the
        # field layer, which still keeps the quotes — so one generated model carried both spellings
        # of the same concept, the very thing the normalization exists to prevent.
        @test occursin(
            "list_field = Models.CharField(max_length=2, default=\"UP\", " *
            "choices=((\"UP\", \"Upload\"), (\"GS\", \"Sheets\")))",
            generated,
        )
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: a choices literal is read with the shared scanner (#342)
# `parse_choices` split on EVERY comma and threw InvalidMigrationError from
# OUTSIDE the field-construction try. A comma inside a human-readable label —
# "Committed, with caveats" — therefore aborted the whole import: no file
# written, every model lost. That is verbatim the failure this issue exists to
# remove, in the function the issue asks to rewrite.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reads choices literals with the bracket-aware scanner" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_choices_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_choices_scanner_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # A comma inside a label is content, not a separator.
        @test occursin(
            "with_comma = Models.CharField(max_length=3, default=\"a\", " *
            "choices=((\"a\", \"Alpha, first\"),))",
            generated,
        )

        # A list of LISTS is valid Django. It used to import as an empty `choices=()` with no
        # warning at all — a documented limitation that the scanner rebase removes.
        @test occursin(
            "lists_field = Models.CharField(max_length=2, default=\"A\", " *
            "choices=((\"A\", \"Alpha\"), (\"B\", \"Beta\")))",
            generated,
        )

        # A genuinely malformed entry is reported and skipped; the good one beside it survives, so
        # the leniency is per entry rather than a blanket bail-out.
        @test occursin("has a choices entry that is not a (value, label) pair", generated)
        @test occursin(
            "crooked = Models.CharField(max_length=2, default=\"A\", choices=((\"A\", \"Alpha\"),))",
            generated,
        )
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: an abstract base's enum resolves from its children (#342)
# Inherited statements are merged into the child and processed under the CHILD's
# name, so a base declaring both the enum and a field using it hands the child a
# reference that is nowhere in its own scope. The importer then reported it as
# "not defined in this file" about an enum three lines above — a marker stating
# something the reader can see is false.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer resolves an enum declared on an abstract base" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_choices_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_choices_abstract_unit.jl",
    )

    try
        generated = read(generated_path, String)

        @test occursin(
            "switch_state = Models.CharField(max_length=3, default=\"ON\", " *
            "choices=((\"ON\", \"Switched on\"), (\"OFF\", \"Switched off\")))",
            generated,
        )
        # ...and no marker claims the base's enum is missing.
        @test !occursin("`SwitchState`, which this file does not define", generated)
        # The abstract base itself emits no table.
        @test !occursin(r"(const )?Audited(::Models\.ModelType)? = Models\.Model\(", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: a dotted default that is not an enum is left alone (#342)
# Enum resolution runs on EVERY option value. Capturing any dotted `default=`
# made `default=uuid.uuid4` and `default=timezone.now` disappear from fields
# that have nothing to do with enumerations — an undocumented behavior change,
# reported with a diagnostic that named the wrong thing.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer does not treat every dotted default as an enum" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_choices_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_choices_dotted_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # Kept exactly as before this change.
        @test occursin("ident = Models.CharField(max_length=36, default=\"uuid.uuid4\")", generated)
        # ...and the datetime-callable mapping still wins for `timezone.now`.
        @test occursin("made_at = Models.DateTimeField(auto_now_add=true)", generated)
        # Neither is reported as an enumeration.
        @test !occursin("`uuid`, which this file does not define", generated)
        @test !occursin("`timezone`, which this file does not define", generated)

        # But a dotted default that IS kept verbatim is still reported. `External.active` is an enum
        # member spelled unconventionally and is indistinguishable from `uuid.uuid4` by syntax
        # alone — so the value is left untouched and the reader is told an expression landed in the
        # schema as literal text. Keeping it AND saying nothing is the silent gain the contract
        # forbids.
        @test occursin("a = Models.CharField(max_length=40, default=\"External.active\")", generated)
        @test occursin("an expression the importer cannot evaluate — kept verbatim as text", generated)

        # `.value` on an UNRESOLVABLE enum. The member-attribute peel cannot fire, so `.value`
        # counting as an enum-shaped attribute is the only thing keeping the literal out of the
        # schema — dropped and reported, not kept verbatim like `External.active` above.
        @test occursin("b = Models.CharField(max_length=40)", generated)
        @test !occursin("\"External.ACTIVE.value\"", generated)

        # `.value` resolves to the member's stored value — it is an ordinary way to spell a default,
        # and rejecting it cost the resolvable `choices` as well via the safety net.
        @test occursin(
            "with_value = Models.CharField(max_length=10, default=\"NEW\", " *
            "choices=((\"NEW\", \"New\"), (\"OLD\", \"Old\")))",
            generated,
        )
        # `.label` is display text, not a stored value: dropped and named, choices kept.
        @test occursin("which is the member's label rather than its stored value", generated)
        @test occursin(
            "with_label = Models.CharField(max_length=10, " *
            "choices=((\"NEW\", \"New\"), (\"OLD\", \"Old\")))",
            generated,
        )

        # `choices` naming a module-level constant. Until #948 this asserted the option was
        # DROPPED as "a name rather than a literal" — but the fixture binds `PHASE_CONSTANT` to
        # a tuple literal above the class, so Python reads exactly these two choices, and now so
        # does the importer. An unresolvable `choices` name is covered by #948's drop testset.
        @test occursin("s = Models.CharField(max_length=3, " *
                       "choices=((\"A\", \"Active\"), (\"I\", \"Inactive\")))", generated)
        @test !occursin("`choices=PHASE_CONSTANT`", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: enum member values the importer cannot read (#342)
# `CAR = auto()` is a documented Django idiom. Imported verbatim it gives
# every member the value "auto()" — duplicates that then PASS validation,
# because the default is literally in the set. Wrong metadata kept in silence is
# the mirror of a silent drop, and this importer's contract forbids both.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reports enum members whose values are not literals" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_choices_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_choices_nonliteral_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # `auto()` never reaches the output as a value...
        @test !occursin("auto()\"", generated)
        @test occursin("have values the importer cannot read", generated)
        @test occursin("variety = Models.CharField(max_length=10)", generated)

        # An enum with no members cannot supply choices.
        @test occursin("`Empty` declares no members", generated)
        @test occursin("no_members = Models.CharField(max_length=5)", generated)

        # A gettext-wrapped label is unwrapped: the wrapper is i18n plumbing, not the display text.
        @test occursin(
            "colour = Models.CharField(max_length=10, default=\"BLUE\", " *
            "choices=((\"BLUE\", \"Blue\"), (\"GREEN\", \"Green\"), (\"MIXED\", \"Mixed\")))",
            generated,
        )
        @test !occursin("_(\\\"Blue\\\")", generated)

        # A COMPOUND label unwraps to the fragment `a") + _("b`. Falling back to Django's derived
        # label keeps that fragment out of the generated file as display text. Only the LABEL
        # degrades this way; a non-literal VALUE drops the option, because a value is schema.
        @test occursin("(\"MIXED\", \"Mixed\")", generated)
        @test !occursin("+ _(", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: a resolved `None` member is not mistaken for a drop (#342)
# `parse_value("None")` is `nothing`, and `nothing` was also the "drop this
# option" signal. A member declared `VOID = None, "Void"` therefore made the
# option vanish with no warn and no marker — the one thing this importer
# promises never to do. The two now use distinct sentinels.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer distinguishes a None member value from a dropped option" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_choices_forms.txt")
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = "django_choices_none_unit.jl",
    )

    try
        generated = read(generated_path, String)

        # The field imports with its choices...
        @test occursin("x = Models.CharField(max_length=3, null=true, choices=(", generated)
        # ...and nothing about it is reported, because nothing about it was dropped. A silent drop
        # would look identical in the declaration, so the absence of a marker is the assertion.
        @test !occursin("on 'NoneMember'", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: the choices output is loadable Julia (#342)
# Everything above is downstream of this. The whole issue is an import that ends
# as a stack trace and no file at all, so the file existing, parsing, evaluating
# and carrying the right choices on the right field is the real assertion.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer emits a choices-carrying module that evaluates" begin
    fixture = joinpath(@__DIR__, "fixtures", "django_models_choices_forms.txt")
    output_file = "django_choices_evaluates_unit.jl"
    config_key, db_dir_existed, generated_path = import_fixture_to_temp(
        fixture;
        output_file = output_file,
    )

    try
        sandbox = Module()
        Core.eval(sandbox, Meta.parse(read(generated_path, String)))
        # Read back through `Core.eval`: the module was defined during this call, so its bindings
        # are newer than this frame's world age and a direct `getfield` raises UndefVarError.
        modelof(sym) = Core.eval(sandbox, :(django_choices_evaluates_unit.$sym))

        batch = modelof(:ImportBatch)
        @test batch.fields["status"].choices ==
              (("DRAFT", "Processing"), ("APPLIED", "Committed"), ("IN_PROGRESS", "In Progress"))
        @test batch.fields["status"].default == "DRAFT"

        # An IntegerChoices on a CharField: parse_choices stringifies the values and CharField
        # coerces the Int default, so both enum kinds land correctly.
        row = modelof(:ImportRow)
        @test row.fields["priority"].choices == (("1", "Low"), ("2", "High"))
        @test row.fields["priority"].default == "1"

        # A degraded field keeps its column and loses only the enumeration.
        rel = modelof(:RaceReport)
        @test rel.fields["source_tag"].choices === nothing
        @test rel.fields["source_tag"].default === nothing
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#371): the label is what decides, not the arity
#
# A single-app import with a `django_prefix` HAS an app label — `django_prefix` *is* the Django app
# label — so its markers are qualified on the same rule a multi-app import uses. That is not a new
# behaviour so much as the end of an inconsistency: relation markers already went through
# `_django_ref_label`, so one generated file used to carry `'myapp.Legacy'` from a degraded relation
# and `'Legacy'` from the `Meta.db_table` marker three lines away.
#
# Both halves are asserted from ONE source imported twice, because the claim is a difference: the
# unlabelled arity must be unchanged, and only a paired assertion can show that the qualification
# comes from the label rather than from the fix firing everywhere.
# ─────────────────────────────────────────────────────────────────────────────
@testset "markers are qualified under a django_prefix and bare without one (#371)" begin
    source = """
from django.db import models

class Legacy(models.Model):
    full_name = models.CharField(max_length=10)
    tags = HStoreField()
    phase = models.CharField(max_length=5, default=Status.DRAFT)

    class Meta:
        db_table = LEGACY_TABLE
        ordering = ['full_name']
        unique_together = EXTERNAL_KEY
        indexes = [models.Index(fields=['no_such'], name='ix_ghost')]
"""

    generated, config_key, db_dir_existed = import_django_source(source; django_prefix = "myapp",
                                                                 output_file = "qualified_prefix.jl")
    try
        # One marker per producing mechanism: the field walker, the option parser, the inline
        # `_import_django_apps` sites, and two of the Meta helpers.
        @test occursin("# PormG: field 'tags' on 'myapp.Legacy'", generated)
        @test occursin("# PormG: field 'phase' on 'myapp.Legacy' references `Status`", generated)
        @test occursin("# PormG: Meta.db_table on 'myapp.Legacy' is not a string literal", generated)
        @test occursin("# PormG: Meta.ordering on 'myapp.Legacy'", generated)
        @test occursin("# PormG: Meta.unique_together on 'myapp.Legacy' is not a tuple or list",
                       generated)
        @test occursin("# PormG: an index on 'myapp.Legacy' was dropped", generated)

        # Not one site left behind. `on 'Legacy'` cannot match `on 'myapp.Legacy'`.
        @test !occursin("on 'Legacy'", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end

    # The unlabelled arity is untouched: one app, nothing to disambiguate against, and a prefix
    # nobody typed would be a lie about which Django app the class came from.
    bare, key2, existed2 = import_django_source(source; output_file = "unqualified_prefix.jl")
    try
        @test occursin("# PormG: field 'tags' on 'Legacy'", bare)
        @test occursin("# PormG: field 'phase' on 'Legacy' references `Status`", bare)
        @test occursin("# PormG: Meta.db_table on 'Legacy' is not a string literal", bare)
        @test occursin("# PormG: Meta.ordering on 'Legacy'", bare)
        @test occursin("# PormG: Meta.unique_together on 'Legacy' is not a tuple or list", bare)
        @test occursin("# PormG: an index on 'Legacy' was dropped", bare)
        @test !occursin("myapp.", bare)
    finally
        cleanup_import_test!(key2, existed2)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# #420: a Django `related_name` containing `__` is refused, naming the class and attribute.
#
# `__` is PormG's lookup-path separator, so such an accessor registers and is then unaddressable.
# The importer checks it itself rather than letting the field constructor do it, because only this
# site knows which Python class and attribute the value came from — on a project with hundreds of
# models that is the difference between a grep and a line number.
#
# Aborting the import is the right severity rather than a harsh one: Django refuses the same name
# through system check `fields.E309`, so a project that passes `manage.py check` cannot produce it.
# That is why it does not go through the recover-and-continue path `choices`/`default` uses.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer refuses a related_name containing __ (#420)" begin
    source = """
from django.db import models

class Driver(models.Model):
    surname = models.CharField(max_length=50)

class Incident(models.Model):
    lap = models.IntegerField()
    caused_by = models.ForeignKey(Driver, on_delete=models.CASCADE, related_name='incident__driver')
"""
    config_key, db_dir_existed = temp_import_config!()
    try
        err = @test_throws PormG.InvalidMigrationError import_models_from_django(
            source; db = config_key, file = "django_420_unit.jl", force_replace = true)
        msg = err.value.msg
        # The class and the attribute — the whole reason the check lives here.
        @test occursin("Incident", msg)
        @test occursin("caused_by", msg)
        # The offending value verbatim, never a fragment.
        @test occursin("incident__driver", msg)
        # Cites the Django check, so a reader can confirm their own project was already invalid —
        # and only the one that fired, which is what distinguishes this from the E308 case below.
        @test occursin("fields.E309", msg)
        @test !occursin("fields.E308", msg)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# #420 control: a clean `related_name` still imports and still reaches the generated file.
#
# Without this the testset above would pass just as well if the importer had started rejecting
# `related_name` outright.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer still carries a clean related_name (#420 control)" begin
    source = """
from django.db import models

class Driver(models.Model):
    surname = models.CharField(max_length=50)

class Incident(models.Model):
    lap = models.IntegerField()
    caused_by = models.ForeignKey(Driver, on_delete=models.CASCADE, related_name='incident_driver')
"""
    generated, config_key, db_dir_existed = import_django_source(source; output_file = "django_420_ok.jl")
    try
        @test occursin("related_name=\"incident_driver\"", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# #420, second mechanism at the importer: a Django `related_name` ending in `_`.
#
# Django separates the two as `fields.E308` (must not end with an underscore) and `fields.E309` (must
# not contain `__`). PormG treats them as one rule because they have one consequence, but the
# message must still cite the check that actually fired — naming both would name one that did not
# apply, in the same sentence that branches to explain the right mechanism.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer refuses a related_name ending in _ and cites E308 (#420)" begin
    source = """
from django.db import models

class Driver(models.Model):
    surname = models.CharField(max_length=50)

class Incident(models.Model):
    lap = models.IntegerField()
    caused_by = models.ForeignKey(Driver, on_delete=models.CASCADE, related_name='incidents_')
"""
    config_key, db_dir_existed = temp_import_config!()
    try
        err = @test_throws PormG.InvalidMigrationError import_models_from_django(
            source; db = config_key, file = "django_420b_unit.jl", force_replace = true)
        msg = err.value.msg
        @test occursin("Incident", msg)
        @test occursin("caused_by", msg)
        @test occursin("incidents_", msg)
        # The trailing-underscore explanation, not the separator one.
        @test occursin("traversing an accessor appends the separator", msg)
        # E308, and NOT E309 — the message names only the check that fired.
        @test occursin("fields.E308", msg)
        @test !occursin("fields.E309", msg)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: one Python string literal, told apart from an expression (#497)
# `parse_value` tested its quotes with `startswith`/`endswith` and unquoted with the BYTE slice
# `value[2:end-1]` — the third copy of the two defects #475 fixed in the introspection cleaners.
# So `'São José'` threw `StringIndexError` and `'a' + 'b'` was unquoted to the mangled `a' + 'b`
# and stored as a literal default. Asserted on the helpers directly because the table below is a
# grid of one-input discriminations — an escape decoded or not, a delimiter counted or not — and
# routing each through a whole `models.py` would say the same thing at a tenth of the resolution.
# The end-to-end consequence is the next testset's job.
# ─────────────────────────────────────────────────────────────────────────────
@testset "parse_value reads one Python literal and refuses an expression (#497)" begin
    pv = PormG.Migrations.parse_value
    sp = PormG.Migrations._strip_py_quotes
    ql = PormG.Migrations._py_quoted_literal
    # A real backslash, built rather than escaped. These assertions are ABOUT backslashes, and
    # `Char(92)` keeps the source unambiguous about how many each input actually holds.
    B = string(Char(92))

    # Controls first: ordinary quoted values, both quote styles, and the empty string are unchanged.
    # These are what a fix could plausibly break, so they are pinned before anything else.
    @test pv("'Ferrari'") == "Ferrari"
    @test pv("\"Ferrari\"") == "Ferrari"
    @test pv("''") == ""
    @test pv("\"\"") == ""

    # The crash. `end-1` is a BYTE offset, so it lands on a UTF-8 continuation byte whenever the
    # character before the closing quote is multibyte — and the throw was not local to the field,
    # it aborted the whole import. `'Räikkönen'` is the near-miss that let this survive a
    # read-through: it ends in an ASCII `n`, so the byte slice happened to land correctly.
    for (lit, want) in ("'São José'" => "São José", "'café'" => "café", "'日本語'" => "日本語",
                        "'é'" => "é", "'Räikkönen'" => "Räikkönen")
        @test pv(lit) == want
        @test sp(lit) == want              # the sibling helper agrees
    end
    @test pv("\"São José\"") == "São José" # the double-quoted branch too

    # The mangling. A concatenation's first and last characters are quotes, which is why
    # `startswith`/`endswith` could never tell it from a literal. It is now kept VERBATIM — still
    # not the value Python would compute, but visibly the source expression rather than a
    # plausible-looking string, and `parse_field_args` reports it (next testset).
    @test !ql("'a' + 'b'")
    @test pv("'a' + 'b'") == "'a' + 'b'"
    @test pv("\"a\" + \"b\"") == "\"a\" + \"b\""
    @test sp("'a' + 'b'") == "'a' + 'b'"   # the `parse_choices` path, ungated before #497

    # Python's escape convention, NOT SQL's — the one semantic difference from #475's helpers.
    # Python backslash-escapes an interior quote, and reads `'it''s'` as two ADJACENT literals
    # concatenated (`its`), so borrowing SQL's doubled-quote rule would accept it as one literal
    # and unquote it to `it's` — a value the source never denotes.
    @test pv("'it" * B * "'s'") == "it's"
    @test !ql("'it''s'")
    @test pv("'it''s'") == "'it''s'"
    @test pv("'a" * B * B * "b'") == "a" * B * "b"      # a doubled backslash collapses to one
    @test pv("'line" * B * "nend'") == "line" * Char(10) * "end"
    # Numeric and unicode escapes are left verbatim on purpose — a hand-rolled decoder is where
    # surrogates and the octal/`\0` ambiguity go wrong, and a visible `é` is recoverable.
    @test pv("'caf" * B * "u00e9'") == "caf" * B * "u00e9"
    # A trailing backslash escapes the closing quote, so the literal is unterminated, not one value.
    @test !ql("'tail" * B * "'")
    # The three places a hand-written index walk actually goes wrong, all at the CLOSING quote —
    # the assertions above put their backslashes mid-string, where an off-by-one is masked by the
    # characters that follow. An escaped backslash there terminates the literal; a third backslash
    # escapes the quote again and it does not; and a mismatched delimiter never closes at all.
    @test ql("'tail" * B * B * "'")
    @test pv("'tail" * B * B * "'") == "tail" * B
    @test !ql("'tail" * B * B * B * "'")
    @test ql("'a" * B * "''")               # an escaped quote immediately before the closing one
    @test pv("'a" * B * "''") == "a'"
    @test !ql("'abc\"")                     # opens with ' and ends with " — never closed

    # A LONE quote is not a literal. It used to satisfy both `startswith` and `endswith`, and the
    # byte slice then reduced it to the empty string with no warning at all.
    @test pv("'") == "'"
    @test pv("\"") == "\""

    # A TRIPLE-quoted string is not one literal either — its interior quotes are neither doubled nor
    # escaped. `_meta_string_literal`'s residual-quote gate depends on this staying rejected, which
    # is what keeps a triple-quoted `db_table` refused rather than applied.
    @test !ql("\"\"\"arch_legacy\"\"\"")
    @test pv("\"\"\"arch_legacy\"\"\"") == "\"\"\"arch_legacy\"\"\""

    # A LONG literal is read, not thrown at. Found in review: the first fix expressed this predicate
    # as `r"^'(?:[^'\\]|\\.)*'$"`, whose per-character recursion raises `PCRE.exec error: JIT stack
    # limit reached` at roughly 43_700 characters — an uncaught error out of `parse_value` that would
    # abort the whole import over one long `TextField` default, i.e. the exact failure this issue
    # exists to remove, reached through a different door. The scan that replaced it is linear.
    long_value = "'" * repeat("Interlagos ", 20_000) * "'"
    @test ql(long_value)
    @test length(pv(long_value)) == 220_000

    # Python's STRING PREFIXES. An f-string's value depends on names that exist only at runtime, and
    # raw and bytes literals carry their own escape rules, so none of the three is a value PormG can
    # know. The pair that DISCRIMINATES is `op`/`!ql` — that combination is what routes the value to
    # the report in `parse_field_args`, and the next testset pins that it actually lands. `pv` is a
    # control here, not a guard: a prefixed literal never started with a quote, so the pre-#497 code
    # already fell through to the verbatim branch and would pass this line unchanged.
    op = PormG.Migrations._py_opens_string
    for prefixed in ("f'{p}-x'", "r'C:" * B * "temp'", "b'bytes'", "rb'raw'", "u'unicode'")
        @test op(prefixed)
        @test !ql(prefixed)
        @test pv(prefixed) == prefixed        # control: verbatim, quotes and prefix intact
    end
    # ...and the opener test must not claim an ordinary dotted name. `uuid.uuid4` consumes its two
    # leading `u`s and then finds `i` rather than a quote, which is the case that makes a naive
    # "starts with a string prefix" test wrong.
    @test !op("uuid.uuid4")
    @test !op("update")
    @test !op("None")
    @test !op("")
    @test op("'plain'")                        # a bare quote still opens a string

    # The non-string branches of `parse_value` are untouched by all of the above.
    @test pv("True") === true
    @test pv("False") === false
    @test pv("None") === nothing
    @test pv("42") === 42
    @test pv("uuid.uuid4") == "uuid.uuid4"
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: an accented models.py imports, and an expression default is reported (#497)
# End to end, because the failure this issue is about was never local to one value: the
# `StringIndexError` escaped `parse_field_args` uncaught and killed the entire import, so no file
# was written for any model in it. The importer's whole purpose is reading a `models.py` PormG did
# not write, which is exactly the population carrying accented text.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reads accented values and reports an expression default (#497)" begin
    source = """
from django.db import models

class Wheelman(models.Model):
    # The crash: the character before the closing quote is multibyte.
    city = models.CharField(max_length=60, default='São José')
    # The near-miss that read fine before the fix — kept so the two stay distinguishable.
    nickname = models.CharField(max_length=60, default='Räikkönen')
    # An escaped interior quote is Python's spelling, not SQL's doubled one.
    motto = models.CharField(max_length=60, default='it%BS%'s quick')
    # The mangling: kept verbatim and reported, never passed off as the string a' + 'b.
    ref_code = models.TextField(default='a' + 'b')
    # An f-string is a string literal whose value lives at runtime. `TextField` accepts any string,
    # so without this report its own source text becomes the default with nothing saying so.
    tag_line = models.TextField(default=f'{tag_prefix}-x')

    class Meta:
        # The byte slice also reached Meta, and `_meta_string_literal`'s callers for a constraint
        # `name=` sit OUTSIDE their try blocks — so an accented name aborted the import too.
        db_table = 'inscrição'
        constraints = [
            models.UniqueConstraint(fields=['city'], name='única_city'),
        ]

class Later(models.Model):
    # Declared last on purpose: it proves one degrade does not cost the rest of the file.
    full_name = models.CharField(max_length=30)
"""
    config_key, db_dir_existed = temp_import_config!()
    output_file = "django_497_unit.jl"
    # `motto`'s Python source must carry a REAL backslash before its interior quote — that is the
    # whole point of the case, and writing it as a Julia escape would put a bare `'` in the fixture.
    source = replace(source, "%BS%" => string(Char(92)))

    try
        # The warning carries the field as STRUCTURED metadata, so assert on `kwargs` — a
        # message-only matcher would silently stop discriminating.
        logs, _ = Test.collect_test_logs() do
            import_models_from_django(
                source; db = config_key, file = output_file, force_replace = true,
            )
        end
        kept = [r for r in logs
                if r.level == Logging.Warn &&
                   occursin("default is not one readable string literal", string(r.message))]
        # Exactly the two unreadable defaults, and no more — a report that fires on `city` or
        # `motto` would mean the literal test had gone back to being a quote count.
        @test Set(Dict(r.kwargs)[:field] for r in kept) == Set(["ref_code", "tag_line"])
        @test length(kept) == 2

        generated = read(joinpath(config_key, output_file), String)

        # The accented values arrive intact, and the import completed.
        @test occursin("city = Models.CharField(max_length=60, default=\"São José\")", generated)
        @test occursin("nickname = Models.CharField(max_length=60, default=\"Räikkönen\")", generated)
        @test occursin("motto = Models.CharField(max_length=60, default=\"it's quick\")", generated)

        # The expression default: verbatim, WITH its quotes, plus the marker. Assert the mangled
        # form is absent by name — that string is what shipped into a generated model file before.
        @test occursin("# PormG: field 'ref_code' on 'Wheelman' has `default='a' + 'b'`", generated)
        @test occursin("cannot read as one string literal", generated)
        @test occursin("# PormG: field 'tag_line' on 'Wheelman' has `default=f'{tag_prefix}-x'`", generated)
        @test occursin("tag_line = Models.TextField(default=\"f'{tag_prefix}-x'\")", generated)
        @test !occursin("default=\"a' + 'b\"", generated)

        # Accented Meta values: the table name and the constraint name both survive.
        @test occursin("db_table = \"inscrição\"", generated)
        @test occursin("name = \"única_city\"", generated)
        @test !occursin("Meta.db_table on 'Wheelman' is not a string literal", generated)

        # Every model in the file is still there. Before the fix this whole file produced nothing.
        @test occursin("Wheelman::Models.ModelType = Models.Model(", generated)
        @test occursin("Later::Models.ModelType = Models.Model(", generated)
        @test occursin("full_name = Models.CharField(max_length=30)", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: the three shapes that stored a value the source never denotes (#501)
# #497 gave the importer a "is this exactly one Python string literal" predicate and a report for a
# `default` it cannot evaluate. Three shapes still slipped past that contract, each storing a value
# the source never wrote, and two of them saying nothing at all. Asserted on the helpers here — this
# is a grid of one-input discriminations, and routing every row through a whole `models.py` would
# say the same thing at a tenth of the resolution. The end-to-end consequence is the next testset.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the importer reads a call, a continuation and a non-literal choices entry (#501)" begin
    lc = PormG.Migrations._py_looks_like_call
    pc = PormG.Migrations.parse_choices
    ll = PormG.Migrations._py_logical_lines
    # A real backslash, built rather than escaped. Every assertion below is ABOUT backslashes, and
    # `Char(92)` keeps the source unambiguous about how many each input actually holds.
    B = string(Char(92))
    NL = string(Char(10))

    # -- (b) "looks like a call" -----------------------------------------------------------------
    # The shape that fell between the two reports that already existed: `_ENUM_REF_RE` rejects
    # anything containing a paren, so the dotted-default report never fired, and #497's report needs
    # the value to OPEN like a string, which `uuid.uuid4()` does not.
    @test lc("uuid.uuid4()")
    @test lc("os.getenv('X')")
    @test lc("Decimal('0.00')")
    @test lc("timezone.now()")
    @test lc("_('Blue')")                  # a leading underscore is a valid Python identifier
    @test lc("f( a, b )")
    # ...and it must not claim anything the other channels already own, or any plain value. The
    # BARE dotted name is the discriminating pair with the first row: identical but for the parens,
    # and reported by a different channel, so a predicate matching both would double-report it.
    @test !lc("uuid.uuid4")
    @test !lc("None"); @test !lc("True"); @test !lc("42"); @test !lc("")
    @test !lc("'a' + 'b'")                 # opens with a quote - #497's channel
    @test !lc("f'{p}-x'")                  # an f-string is not a call, whatever it looks like
    @test !lc("(1, 2)")                    # a tuple has no callee
    @test !lc("[1, 2]")
    @test !lc("uuid.uuid4() + 1")          # a call is not the WHOLE value, so it is not one value

    # -- (a) a choices entry that is not one literal ---------------------------------------------
    # `skipped` and `verbatim` are two different problems: the first was DROPPED, the second was
    # KEPT carrying source text. Reusing one message for both would state the wrong reason, which is
    # why #497 filed this rather than bending the existing channel.
    skipped = String[]; verbatim = String[]
    got = pc("[('a' + 'b', 'Labelled'), ('c', 'Cee')]", skipped, verbatim)
    @test got == (("'a' + 'b'", "Labelled"), ("c", "Cee"))   # the sibling entry survives intact
    @test isempty(skipped)                                 # it IS a (value, label) pair
    @test verbatim == ["('a' + 'b', 'Labelled')"]            # ...whose value half is not one literal

    # A gettext-wrapped LABEL is unwrapped first, matching `_parse_enum` - so Django's commonest
    # label spelling neither earns a report nor stores `_("Alpha")` as the display text.
    skipped = String[]; verbatim = String[]
    @test pc("[('x', _('Alpha')), ('y', 'Bee')]", skipped, verbatim) == (("x", "Alpha"), ("y", "Bee"))
    @test isempty(verbatim) && isempty(skipped)

    # Numbers are literals. Without this the report would fire on every IntegerChoices-shaped inline
    # list - the false positive that would make the new channel noise rather than signal.
    skipped = String[]; verbatim = String[]
    @test pc("[(1, 'One'), (2, 'Two')]", skipped, verbatim) == (("1", "One"), ("2", "Two"))
    @test isempty(verbatim) && isempty(skipped)

    # ...and a number is stored as what it DENOTES, matching the enum path. Carrying `0x1F` and
    # `1_000` as source text declared an enumeration no row can match, and made one generated file
    # hold two spellings of the same concept - the inline list saying `"0x1F"` where the
    # `IntegerChoices` spelling of the identical enumeration says `"31"`. Silent, because a `default`
    # written the same way agrees with it and passes validation.
    skipped = String[]; verbatim = String[]
    @test pc("[(0x1F, 'Hex'), (1_000, 'Thousand')]", skipped, verbatim) == (("31", "Hex"), ("1000", "Thousand"))
    @test isempty(verbatim) && isempty(skipped)
    @test PormG.Migrations._py_scalar_text("0x1F") == "31"   # the shared canonicalizer, named

    # The pre-existing channel is unchanged: a bare name has nothing to read at all.
    skipped = String[]; verbatim = String[]
    @test pc("STATUS_CHOICES", skipped, verbatim) == ()
    @test skipped == ["STATUS_CHOICES"] && isempty(verbatim)

    # -- (c) a line continuation inside a string literal ------------------------------------------
    # Python joins the lines: the value is `line1line2`, with the backslash and the newline both
    # denoting nothing. Verify the fixture's BYTES before asserting on them - a literal backslash
    # written through tool input loses an escape level, and these tests mean nothing if it did.
    fold_src = "x = 'line1" * B * NL * "line2'" * NL
    @test count(==(UInt8(92)), collect(codeunits(fold_src))) == 1   # exactly one backslash
    @test count(==(UInt8(10)), collect(codeunits(fold_src))) == 2   # its newline, plus the trailing one
    @test [s.text for s in ll(fold_src)] == ["x = 'line1line2'"]

    # Inside a call - the shape #501 filed. It was SILENTLY wrong rather than merely wrong: the
    # folded value was a WELL-FORMED literal (a backslash-space reads as an unknown escape), so
    # `_py_quoted_literal` accepted it and the "kept verbatim" report never fired.
    call_src = "n = models.CharField(max_length=60, default='line1" * B * NL * "line2')" * NL
    @test [s.text for s in ll(call_src)] ==
          ["n = models.CharField(max_length=60, default='line1line2')"]

    # The continuation line's leading whitespace is string CONTENT, not indentation.
    @test [s.text for s in ll("x = 'a" * B * NL * "      b'" * NL)] == ["x = 'a      b'"]

    # An ESCAPED backslash is data followed by a real newline, not a continuation. Only a
    # triple-quoted literal may legally span a newline that way, so that is the fixture.
    Q3 = repeat(string(Char(34)), 3)
    esc = [s.text for s in ll("x = " * Q3 * "a" * B * B * NL * "b" * Q3 * NL)]
    @test esc == ["x = " * Q3 * "a" * B * B * NL * "b" * Q3]
    # ...while an UNescaped one folds there too, as Python does.
    @test [s.text for s in ll("x = " * Q3 * "a" * B * NL * "b" * Q3 * NL)] == ["x = " * Q3 * "ab" * Q3]

    # A RAW literal is the one place the fold must NOT happen, and it absorbs the newline instead.
    # Measured against CPython 3: both `r'a\<NL>b'` and the triple-quoted form are legal and
    # evaluate to the four code points `a`, backslash, newline, `b` - a raw literal has no line
    # continuation to consume the pair, so both characters are content. Reproducing that exactly is
    # what keeps the importer from FABRICATING `ab`.
    # The prefix test itself, directly: two of its details are load-bearing and neither shows up in
    # the end-to-end fixtures. Python allows at most TWO prefix letters, so a one-letter lookback
    # misses `rb'…'`; and the run must start at a token boundary, or a name ending in `r` in front
    # of a quote would be read as a raw literal.
    hrp = PormG.Migrations._has_raw_prefix
    for s in ("r'x'", "R'x'", "rb'x'", "br'x'", "Rb'x'", "fr'x'", "rf'x'")
        @test hrp(s, findfirst(==('\''), s))          # the quote index, whatever the prefix width
    end
    # `1r'x'` is what covers the `isdigit` half of the boundary test; `myvar'x'`/`char'x'` cover
    # `isletter` and `_r'x'` the underscore.
    for s in ("'x'", "f'x'", "u'x'", "b'x'", "myvar'x'", "char'x'", "_r'x'", "1r'x'")
        @test !hrp(s, findfirst(==('\''), s))
    end
    # A quote at the very start has nothing before it - the index guard, not an exception.
    @test !hrp("'x'", 1)
    # ...and a multibyte character immediately before a REAL prefix is what exercises the byte-
    # indexed step back. `á'x'` would not: with no prefix letter the function returns before ever
    # reaching `prevind`, so it proves nothing about the line this is here to cover.
    @test !hrp("ár'x'", findfirst(==('\''), "ár'x'"))
    @test !hrp("ébr'x'", findfirst(==('\''), "ébr'x'"))

    raw_call = "n = models.CharField(default=r'a" * B * NL * "b')" * NL
    @test [s.text for s in ll(raw_call)] == ["n = models.CharField(default=r'a" * B * NL * "b')"]
    # ...and the value is still never mistaken for something readable: a raw literal fails the
    # one-literal test and passes the opens-like-a-string test, which is the pair that routes it to
    # the "kept verbatim" report (the next testset pins that it lands).
    @test !PormG.Migrations._py_quoted_literal("r'a" * B * NL * "b'")
    @test PormG.Migrations._py_opens_string("r'a" * B * NL * "b'")

    # The two STRUCTURAL cases, which are why absorbing the newline matters more than the value
    # does. Both cost a *sibling field*, and both did so with nothing in the artifact to show it.
    #
    # At bracket depth 0 the raw literal used to split into two statements, the second at indent 0 -
    # which closes the enclosing class, dropping every field declared after it. No warning at all
    # fired, because the scan ends balanced.
    depth0_raw = "class B(models.Model):" * NL * "    HELP = r'a" * B * NL * "b'" * NL *
                 "    later_col = models.CharField(max_length=5)" * NL
    @test [(s.indent, s.text) for s in ll(depth0_raw)] ==
          [(0, "class B(models.Model):"), (4, "HELP = r'a" * B * NL * "b'"),
           (4, "later_col = models.CharField(max_length=5)")]

    # And a backslash immediately before the CLOSING quote used to leave `st.escaped` set across the
    # newline, so the quote was swallowed, the literal never terminated, and the next field was
    # merged into this statement and lost. Letting the scanner consume the newline clears the flag.
    trail_raw = "n = models.CharField(default=r'trail" * B * NL * "')" * NL *
                "later_col = models.CharField(max_length=5)" * NL
    @test [s.text for s in ll(trail_raw)] ==
          ["n = models.CharField(default=r'trail" * B * NL * "')",
           "later_col = models.CharField(max_length=5)"]

    # The raw rule is narrower than the triple-quoted one, and the difference is load-bearing. A raw
    # literal absorbs a newline ONLY behind an unescaped backslash - measured against CPython 3:
    #
    #     r'a\<NL>b'     legal, denotes a, backslash, newline, b
    #     r'a<NL>b'      SyntaxError: unterminated string literal
    #     r'a\\<NL>b'    SyntaxError too - the backslash is escaped, so it continues nothing
    #
    # So a BARE newline inside a raw literal must still end the statement, degrading exactly as the
    # identical non-raw shape does. Absorbing every newline in a raw string instead is broader than
    # Python and merges the rest of the file into one statement - which no other assertion here
    # would catch, because every other raw fixture has the backslash.
    bare_raw = "x = r'abc" * NL * "y = models.CharField(max_length=5)" * NL
    @test [s.text for s in ll(bare_raw)] == ["x = r'abc", "y = models.CharField(max_length=5)"]
    # ...and the same degrade for the non-raw spelling, which is the comparison that shows the raw
    # path is not being given a rule of its own.
    @test [s.text for s in ll("x = 'abc" * NL * "y = models.CharField(max_length=5)" * NL)] ==
          ["x = 'abc", "y = models.CharField(max_length=5)"]
    # An ESCAPED backslash before the newline is not a continuation in a raw literal either.
    esc_raw = "x = r'a" * B * B * NL * "b'" * NL
    @test [s.text for s in ll(esc_raw)] == ["x = r'a" * B * B, "b'"]

    # A triple-quoted docstring still absorbs a BARE newline - the pre-existing rule this shares its
    # guard with, so a change to one cannot quietly move the other.
    doc = "class B(models.Model):" * NL * "    " * Q3 * "doc" * NL * "more" * Q3 * NL *
          "    later_col = models.CharField(max_length=5)" * NL
    @test [s.text for s in ll(doc)] == ["class B(models.Model):", Q3 * "doc" * NL * "more" * Q3,
                                        "later_col = models.CharField(max_length=5)"]

    # CRLF reaches the same place: `_py_logical_lines` normalizes line endings before the scan.
    CR = string(Char(13))
    @test [s.text for s in ll("x = 'a" * B * CR * NL * "b'" * NL)] == ["x = 'ab'"]

    # CONTROLS. The fold-to-a-single-space that this branch sits in front of must not move: it is
    # what makes a wrapped call arrive as one statement, and what an ordinary continuation does.
    wrapped = "a = models.ForeignKey(" * NL * "    Other," * NL * "    on_delete=models.CASCADE," * NL * ")" * NL
    @test [s.text for s in ll(wrapped)] == ["a = models.ForeignKey( Other, on_delete=models.CASCADE, )"]
    @test [s.text for s in ll("x = 1 + " * B * NL * "    2" * NL)] == ["x = 1 +  2"]
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: a call, a continuation and a non-literal choices entry reach both channels (#501)
# End to end, because the contract these three broke is a property of the ARTIFACT, not of a helper:
# a `@warn` at import time AND a `# PormG:` marker in the generated file. Two of the three were
# reported by neither channel, and the third stored a backslash and a space that exist in neither
# the Python source nor the value Python computes - while looking well-formed enough that #497's
# report never fired. On CharField-without-choices and TextField the string is ACCEPTED, so
# `DEFAULT 'uuid.uuid4()'` is what a later migrate() would write.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reports a call default and folds a continuation (#501)" begin
    # A double quote, built rather than escaped. The expectations below quote GENERATED Julia
    # source, which is dense in `"` - and the one thing this testset must not do is lose an escape
    # level while asserting about escapes.
    QQ = string(Char(34))
    # The continuation must be a REAL backslash immediately before a REAL newline. Written through
    # a marker and substituted, the way the #497 fixture above does it, because a literal backslash
    # loses an escape level passing through tooling.
    source = """
from django.db import models

class B(models.Model):
    # (c) Python joins these lines: the value is `line1line2`.
    n = models.CharField(max_length=60, default='line1%BS%
line2')
    # (b) a call - reported by neither channel before this change.
    x = models.TextField(default=uuid.uuid4())
    d = models.TextField(default=Decimal('0.00'))
    e = models.TextField(default=os.getenv('X'))
    # The BARE name, reported by the pre-existing dotted channel. Adding parens is the only
    # difference between this line and `x`, so it pins that exactly one channel claims each.
    y = models.TextField(default=uuid.uuid4)
    # (a) one entry is not a literal; its sibling is, and must survive.
    a = models.CharField(max_length=20, choices=[('a' + 'b', 'Labelled'), ('c', 'Cee')])
    # Django's i18n label spelling: unwrapped, stored clean, and NOT reported.
    g = models.CharField(max_length=20, choices=[('x', _('Alpha')), ('y', 'Bee')])
    # Numeric choices must not trip the new report either.
    i = models.CharField(max_length=20, choices=[(1, 'One'), (2, 'Two')])
    # Controls from #497: these must be reported exactly as they were before.
    ctrl1 = models.CharField(max_length=60, default='São José')
    ctrl2 = models.TextField(default='a' + 'b')
    ctrl3 = models.TextField(default=f'{p}')

class Later(models.Model):
    # Declared last on purpose: it proves one degrade does not cost the rest of the file.
    full_name = models.CharField(max_length=30)
"""
    source = replace(source, "%BS%" => string(Char(92)))
    # Assert on the BYTES before asserting on behaviour: exactly one backslash in the whole fixture,
    # and the character right after it is a newline. If tooling ate an escape level this fails here
    # rather than silently turning the assertions below into tautologies.
    units = collect(codeunits(source))
    bs_positions = findall(==(UInt8(92)), units)
    @test length(bs_positions) == 1
    @test units[bs_positions[1] + 1] == UInt8(10)

    config_key, db_dir_existed = temp_import_config!()
    output_file = "django_501_unit.jl"
    try
        # The warnings carry the field as STRUCTURED metadata, so assert on `kwargs` - a
        # message-only matcher would silently stop discriminating.
        logs, _ = Test.collect_test_logs() do
            import_models_from_django(
                source; db = config_key, file = output_file, force_replace = true,
            )
        end
        warns(needle) = [r for r in logs
                         if r.level == Logging.Warn && occursin(needle, string(r.message))]
        fields_of(rs) = Set(Dict(r.kwargs)[:field] for r in rs)

        # (b) EXACTLY the three calls, and the bare name is NOT among them - the two channels must
        # partition the dotted defaults rather than both claiming one.
        calls = warns("default is a call the importer cannot evaluate")
        @test fields_of(calls) == Set(["x", "d", "e"])
        @test length(calls) == 3
        dotted = warns("dotted default kept verbatim")
        @test fields_of(dotted) == Set(["y"])

        # (a) exactly one choices entry is reported, and it is the non-literal one. `g` or `i`
        # appearing here would mean the predicate had become noise rather than signal.
        entries = warns("a choices entry is not one literal")
        @test fields_of(entries) == Set(["a"])
        @test occursin("'a' + 'b'", string(Dict(entries[1].kwargs)[:entry]))

        generated = read(joinpath(config_key, output_file), String)

        # (c) Python's value, carrying neither the backslash nor a space the source never wrote.
        # The old wrong forms are asserted absent BY NAME: one of them shipped into a generated file.
        @test occursin("n = Models.CharField(max_length=60, default=" * QQ * "line1line2" * QQ * ")",
                       generated)
        @test !occursin("line1" * string(Char(92)), generated)
        @test !occursin("line1 line2", generated)
        # ...and it is reported by nothing, because it is not a degrade - it is now read correctly.
        @test !occursin("field 'n' on 'B'", generated)

        # (b) markers name the field, the class and the value, and say what was stored.
        @test occursin("# PormG: field 'x' on 'B' has `default=uuid.uuid4()`, a call the importer " *
                       "cannot evaluate", generated)
        @test occursin("not the value the call returns", generated)
        @test occursin("x = Models.TextField(default=" * QQ * "uuid.uuid4()" * QQ * ")", generated)
        # The bare name keeps its own, differently-worded marker.
        @test occursin("# PormG: field 'y' on 'B' has `default=uuid.uuid4`, an expression", generated)

        # (a) the marker states the TRUE reason. The old channel's wording - "not a (value, label)
        # pair" - is a true sentence about a different defect and must not appear for this entry.
        @test occursin("# PormG: field 'a' on 'B' has a choices entry the importer cannot read as " *
                       "literals", generated)
        @test occursin("not the value it denotes: ('a' + 'b', 'Labelled')", generated)
        @test !occursin("field 'a' on 'B' has a choices entry that is not a (value, label) pair",
                        generated)
        # The sibling entry survived, and the whole option was not dropped.
        @test occursin("a = Models.CharField(max_length=20, choices=((" * QQ * "'a' + 'b'" * QQ *
                       ", " * QQ * "Labelled" * QQ * "), (" * QQ * "c" * QQ * ", " * QQ * "Cee" * QQ *
                       ")))", generated)

        # The gettext label is unwrapped and carries no marker; numbers are untouched by both.
        @test occursin("g = Models.CharField(max_length=20, choices=((" * QQ * "x" * QQ * ", " * QQ *
                       "Alpha" * QQ * "), (" * QQ * "y" * QQ * ", " * QQ * "Bee" * QQ * ")))",
                       generated)
        @test !occursin("field 'g' on 'B'", generated)
        @test occursin("i = Models.CharField(max_length=20, choices=((" * QQ * "1" * QQ * ", " * QQ *
                       "One" * QQ * "), (" * QQ * "2" * QQ * ", " * QQ * "Two" * QQ * ")))",
                       generated)
        @test !occursin("field 'i' on 'B'", generated)

        # #497's controls, unchanged by all of the above.
        @test occursin("ctrl1 = Models.CharField(max_length=60, default=" * QQ * "São José" * QQ *
                       ")", generated)
        @test occursin("# PormG: field 'ctrl2' on 'B' has `default='a' + 'b'`", generated)
        @test occursin("# PormG: field 'ctrl3' on 'B' has `default=f'{p}'`", generated)

        # Every model in the file is still there. Before #497 an unreadable value could cost them all.
        @test occursin("B::Models.ModelType = Models.Model(", generated)
        @test occursin("Later::Models.ModelType = Models.Model(", generated)
        @test occursin("full_name = Models.CharField(max_length=30)", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#948): a field option written as a NAME reads the constant this file binds
#
# `max_length=MAX_LEN` reached the typed constructor as the text "MAX_LEN", which it refused — and
# that refusal aborted the import of every model in every app of the call, with a message naming
# neither the field nor the class. A name bound to a literal earlier in the same models.py (module
# level or the class body, Python's lookup for a class body) is now read; the `Ok` model beside it
# is the blast-radius check.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer reads a same-file constant as a field option's value (#948)" begin
    source = """
from django.db import models
from django.contrib.postgres.fields import ArrayField

MAX_LEN = 10
DIGITS = 7
MAX_TAGS = 4
BIG = 1_000
ALIAS = MAX_LEN
ANNOTATED: int = 6
COL = "wheelman_name"
STATUS_CHOICES = (("A", "Active"), ("I", "Inactive"))
DEFAULT_STATUS = "A"
TYRES = ("SOFT", "HARD")
PREC = 50
LATE_CLS = 50
PAREN = (8)
TRAILING = 9;

class Ok(models.Model):
    full_name = models.CharField(max_length=20)

class Pilot(models.Model):
    CODE_LEN = 3
    PREC = 3
    prec = models.CharField(max_length=PREC)
    late = models.CharField(max_length=LATE_CLS)
    LATE_CLS = 4
    in_parens = models.CharField(max_length=PAREN)
    with_semicolon = models.CharField(max_length=TRAILING)
    full_name = models.CharField(max_length=MAX_LEN, db_column=COL)
    ref_code = models.CharField(max_length=CODE_LEN)
    nickname = models.CharField(max_length=ALIAS)
    biography = models.CharField(max_length=BIG)
    remarked = models.CharField(max_length=ANNOTATED)
    wage = models.DecimalField(max_digits=DIGITS, decimal_places=3)
    status = models.CharField(max_length=1, choices=STATUS_CHOICES, default=DEFAULT_STATUS)
    tags = ArrayField(models.IntegerField(), size=MAX_TAGS)
    circuit_laps = ArrayField(models.IntegerField(), MAX_TAGS)
    squads = ArrayField(models.CharField(max_length=MAX_LEN))
    tyre_set = ArrayField(models.CharField(max_length=12), default=TYRES)
    compound_set = ArrayField(models.CharField(max_length=12), default=["SOFT"])
    attempt_set = ArrayField(models.CharField(max_length=12), default=("SOFT",))
    grid = ArrayField(models.IntegerField(), default=[1, 2])
"""
    generated, config_key, db_dir_existed = import_django_source(source;
                                                                 output_file = "const_948_unit.jl")
    try
        # Every value is the constant's, in the renderer's own spelling. Before the fix the first
        # field of this class aborted the whole import, `Ok` included.
        @test occursin("full_name = Models.CharField(max_length=10, db_column=\"wheelman_name\")", generated)
        @test occursin("ref_code = Models.CharField(max_length=3)", generated)       # class body
        @test occursin("nickname = Models.CharField(max_length=10)", generated)     # ALIAS → MAX_LEN
        @test occursin("biography = Models.CharField(max_length=1000)", generated) # 1_000 is 1000
        @test occursin("remarked = Models.CharField(max_length=6)", generated)    # `X: int = 6`
        # Python's class-body lookup: the class's own binding outranks the module's, but only once it
        # has run — a class binding below the field leaves the module's value in force.
        @test occursin("prec = Models.CharField(max_length=3)", generated)
        @test occursin("late = Models.CharField(max_length=50)", generated)
        @test occursin("in_parens = Models.CharField(max_length=8)", generated) # `(8)` is 8
        @test occursin("with_semicolon = Models.CharField(max_length=9)", generated) # `9;`
        @test occursin("tags = Models.ArrayField(Models.IntegerField(), size=4)", generated)
        @test occursin("circuit_laps = Models.ArrayField(Models.IntegerField(), size=4)", generated) # positional
        @test occursin("squads = Models.ArrayField(Models.CharField(max_length=10))", generated)
        # `choices=STATUS_CHOICES` is the common Django idiom; it used to be dropped as "a name".
        @test occursin("choices=((\"A\", \"Active\"), (\"I\", \"Inactive\"))", generated)
        # A list or tuple default on an ArrayField is the array it denotes. The tuple spelling used
        # to come out as the EMPTY array, silently; the list spelling was refused and dropped.
        @test occursin("tyre_set = Models.ArrayField(Models.CharField(max_length=12), default=\"{SOFT,HARD}\")", generated)
        @test occursin("compound_set = Models.ArrayField(Models.CharField(max_length=12), default=\"{SOFT}\")", generated)
        @test occursin("attempt_set = Models.ArrayField(Models.CharField(max_length=12), default=\"{SOFT}\")", generated)
        @test occursin("grid = Models.ArrayField(Models.IntegerField(), default=\"{1,2}\")", generated)
        # Nothing was dropped and nothing was reported.
        @test !occursin("# PormG: field", generated)

        # The file loads, and the values are the constructed ones, not text.
        sandbox = Module()
        Core.eval(sandbox, Meta.parse(generated))
        @test Core.eval(sandbox, :(isdefined(const_948_unit, :Ok)))
        pilot = Core.eval(sandbox, :(const_948_unit.Pilot))
        @test pilot.fields["full_name"].max_length == 10
        @test pilot.fields["wage"].max_digits == 7
        @test pilot.fields["wage"].decimal_places == 3
        @test pilot.fields["status"].default == "A"
        @test pilot.fields["tags"].size == 4
        @test pilot.fields["squads"].base_field.max_length == 10
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#948): a name the importer cannot read is DROPPED and reported, never kept as text
#
# Kept as text, `db_column=COL` named a column "COL" and `default=uuid4` stored the default "uuid4":
# silent wrong values. An imported name, a name bound only after the class (a NameError in Python),
# and a literal later rebound to a call all read as unresolved. Symbol-valued options
# (`on_delete=CASCADE`) and `default=list` are not constants and pass through as before.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer drops and reports an option naming something it cannot read (#948)" begin
    source = """
from django.db import models
from django.db.models import CASCADE
from django.contrib.postgres.fields import ArrayField
from .constants import IMPORTED_LEN
import uuid

REBOUND = 5
REBOUND = compute_len()
PAIRS = (("A", "Active"),)
COND = 5
if DEBUG:
    COND = 20
INLINE = 5
if DEBUG: INLINE = 20
TRYLEN = 10
try:
    from .local_settings import TRYLEN
except ImportError:
    pass
CHAINED = 3
OTHER = CHAINED = 50
SHIFTED = 64
SHIFTED >>= 1
LOOPED = 10
for LOOPED in (20,): pass
JOINED = 3
OTHER2 = 1; JOINED = 50
CAT = (("a", "A"),) + (("b", "B"),)
SCALAR_CH = "abc"
COMP = [(x, x.upper()) for x in ("a", "b")]
WALRUS = 10
(WALRUS := 50)
WITHN = 10
with ctx() as (first, WITHN):
    pass

class Ok(models.Model):
    full_name = models.CharField(max_length=20)

class Pilot(models.Model):
    a = models.CharField(max_length=IMPORTED_LEN)
    b = models.CharField(max_length=LATER)
    c = models.CharField(max_length=REBOUND)
    d = models.CharField(max_length=5, db_column=UNKNOWN_COL)
    e = models.CharField(max_length=40, default=uuid4)
    f = models.CharField(max_length=PAIRS)
    g = ArrayField(models.IntegerField(), default=[compute(), 2])
    h = models.CharField(max_length=3, choices=UNDEFINED_CHOICES)
    i = models.CharField(max_length=COND)
    j = models.CharField(max_length=INLINE)
    k = models.CharField(max_length=TRYLEN)
    l = models.CharField(max_length=CHAINED)
    m = models.CharField(max_length=SHIFTED)
    n = models.CharField(max_length=LOOPED)
    o = models.CharField(max_length=JOINED)
    p = models.CharField(max_length=3, choices=CAT)
    q = models.CharField(max_length=3, choices=SCALAR_CH)
    r = ArrayField(models.CharField(max_length=12), default=("SOFT"))
    s = models.CharField(max_length=3, choices=COMP)
    t = models.CharField(max_length=WALRUS)
    u = models.CharField(max_length=WITHN)
    team = models.ForeignKey(Ok, on_delete=CASCADE)
    laps = ArrayField(models.IntegerField(), default=list)

LATER = 3
"""
    generated, config_key, db_dir_existed = import_django_source(source;
                                                                 output_file = "const_948_drop.jl")
    try
        # Each column survives without the option, and none of the names reaches the schema.
        @test occursin("a = Models.CharField()", generated)
        @test occursin("b = Models.CharField()", generated)
        @test occursin("c = Models.CharField()", generated)
        @test occursin("d = Models.CharField(max_length=5)", generated)
        @test occursin("e = Models.CharField(max_length=40)", generated)
        @test occursin("f = Models.CharField()", generated)
        @test occursin("g = Models.ArrayField(Models.IntegerField())", generated)
        @test occursin("h = Models.CharField(max_length=3)", generated)
        @test occursin("i = Models.CharField()", generated)
        @test occursin("j = Models.CharField()", generated)
        for fld in ("k", "l", "m", "n", "o", "t", "u")
            @test occursin("$(fld) = Models.CharField()", generated)
        end
        @test occursin("p = Models.CharField(max_length=3)", generated)
        @test occursin("q = Models.CharField(max_length=3)", generated)
        @test occursin("s = Models.CharField(max_length=3)", generated)
        @test !occursin("x.upper()", replace(generated, r"# PormG:[^\n]*" => ""))
        @test occursin("# PormG: field 'q' on 'Pilot' has `choices=SCALAR_CH`, a name bound to a " *
                       "single value, which `choices` cannot take", generated)
        # `("SOFT")` is the string "SOFT", not a one-element tuple, so it is not the array {SOFT}:
        # the ArrayField refuses it and #342's retry drops it, with a marker.
        @test occursin("r = Models.ArrayField(Models.CharField(max_length=12))", generated)
        @test occursin("# PormG: field 'r' on 'Pilot' — `default` rejected and dropped", generated)
        code = replace(generated, r"# PormG:[^\n]*" => "")   # the markers name them on purpose
        @test !occursin("UNKNOWN_COL", code)
        @test !occursin("uuid4", code)
        # One marker per dropped option, naming field, class, option and name.
        for (fld, opt, nm) in (("a", "max_length", "IMPORTED_LEN"), ("b", "max_length", "LATER"),
                               ("c", "max_length", "REBOUND"), ("d", "db_column", "UNKNOWN_COL"),
                               ("e", "default", "uuid4"), ("h", "choices", "UNDEFINED_CHOICES"),
                               # A binding inside an `if` may or may not have run: not a constant.
                               ("i", "max_length", "COND"), ("j", "max_length", "INLINE"),
                               # `try: from .local_settings import TRYLEN` may have rebound it.
                               ("k", "max_length", "TRYLEN"),
                               # Chained, augmented, a `for` target, a `;`-joined line: each rebinds.
                               ("l", "max_length", "CHAINED"), ("m", "max_length", "SHIFTED"),
                               ("n", "max_length", "LOOPED"), ("o", "max_length", "JOINED"),
                               # An expression building a tuple is not one literal display. Read as
                               # one, it kept only the first group, silently.
                               ("p", "choices", "CAT"),
                               # A comprehension is bracketed too, but its body is not entries: read
                               # as one, it imported the choice ("x", "x.upper()").
                               ("s", "choices", "COMP"),
                               # A walrus and a tuple `with` target rebind as well.
                               ("t", "max_length", "WALRUS"), ("u", "max_length", "WITHN"))
            @test occursin("# PormG: field '$(fld)' on 'Pilot' has `$(opt)=$(nm)`, a name the " *
                           "importer cannot resolve to a literal — `$(opt)` was dropped.", generated)
        end
        @test occursin("# PormG: field 'f' on 'Pilot' has `max_length=PAIRS`, a name bound to a " *
                       "tuple or list, which `max_length` cannot take", generated)
        @test occursin("# PormG: field 'g' on 'Pilot' has `default=[compute(), 2]`, which is not a " *
                       "list of literals the importer can read — `default` was dropped.", generated)
        # Symbols by design pass through exactly as before.
        @test occursin("team_id = Models.ForeignKey(\"Ok\", pk_field=\"id\", on_delete=CASCADE)", generated)
        @test occursin("laps = Models.ArrayField(Models.IntegerField(), default=\"{}\")", generated)
        @test occursin("Ok::Models.ModelType = Models.Model(", generated)
        # ...and the file loads.
        sandbox = Module()
        Core.eval(sandbox, Meta.parse(generated))
        @test Core.eval(sandbox, :(isdefined(const_948_drop, :Pilot)))
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end

    # A star import may rebind any name, so a literal bound before it no longer resolves; one bound
    # after it does.
    starred, key2, existed2 = import_django_source("""
from django.db import models

BEFORE = 10
from .constants import *
AFTER = 12

class Pilot(models.Model):
    a = models.CharField(max_length=BEFORE)
    b = models.CharField(max_length=AFTER)
"""; output_file = "const_948_star.jl")
    try
        @test occursin("a = Models.CharField()", starred)
        @test occursin("has `max_length=BEFORE`, a name the importer cannot resolve", starred)
        @test occursin("b = Models.CharField(max_length=12)", starred)
    finally
        cleanup_import_test!(key2, existed2)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer (#948): a constant the constructor refuses is dropped; a field that still fails
# names itself
#
# A constant can resolve to a value the field refuses (`BAD = "ten"`). Like #342's choices/default
# retry, the field is rebuilt without the constant-sourced options and the file says which. #342's
# stage runs first, so a field whose only problem is its default keeps its constant. When nothing
# recovers, the error keeps its type and now carries the field and class.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer recovers from a refused constant and names an unrecoverable field (#948)" begin
    source = """
from django.db import models
from django.contrib.postgres.fields import ArrayField

BAD = "ten"
MAX_LEN = 4

class Ok(models.Model):
    full_name = models.CharField(max_length=20)

class Pilot(models.Model):
    full_name = models.CharField(max_length=BAD)
    acronym = models.CharField(max_length=MAX_LEN, default="much too long")
    squads = ArrayField(models.CharField(max_length=BAD))
    status = models.CharField(max_length=BAD, choices=(("a", "A"),))
"""
    generated, config_key, db_dir_existed = import_django_source(source;
                                                                 output_file = "const_948_retry.jl")
    try
        @test occursin("full_name = Models.CharField()", generated)
        @test occursin("# PormG: field 'full_name' on 'Pilot' — `max_length` (from `BAD`) rejected and " *
                       "dropped: CharField: 'max_length' must be an Integer or a numeric String, " *
                       "got \"ten\". The column is real; check the constant's value.", generated)
        # #342's stage alone recovers this one: the default goes, the constant stays.
        @test occursin("acronym = Models.CharField(max_length=4)", generated)
        @test occursin("# PormG: field 'acronym' on 'Pilot' — `default` rejected and dropped", generated)
        # The element's constant is named as the element's.
        @test occursin("squads = Models.ArrayField(Models.CharField())", generated)
        @test occursin("the element's `max_length` (from `BAD`)", generated)
        # The constant-sourced option is dropped FIRST: the valid inline choices stay.
        @test occursin("status = Models.CharField(choices=((\"a\", \"A\"),))", generated)
        @test occursin("# PormG: field 'status' on 'Pilot' — `max_length` (from `BAD`) rejected", generated)
        @test occursin("Ok::Models.ModelType = Models.Model(", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end

    # Nothing to retry: `DecimalField(primary_key=True)` is refused on its own terms and still
    # aborts, as it should — but as the same FieldValidationError, now naming the field and class.
    config_key2, existed2 = temp_import_config!()
    try
        err = try
            import_models_from_django("""
from django.db import models

class Pilot(models.Model):
    v = models.DecimalField(max_digits=5, decimal_places=2, primary_key=True)
"""; db = config_key2, file = "const_948_fatal.jl", force_replace = true)
            nothing
        catch e
            e
        end
        @test err isa PormG.FieldValidationError
        @test occursin("Error processing field 'v' in class 'Pilot': DecimalField cannot be used " *
                       "as a Primary Key", sprint(showerror, err))
    finally
        cleanup_import_test!(config_key2, existed2)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# #1333: a field constructor refuses a keyword it does not accept, so the importer drops the Django
# options with no PormG counterpart itself, where it can name the class and field, instead of letting
# one of them abort the whole import. Expected: the import completes; `points` comes through as a
# plain IntegerField with the existing lost-key marker (#369), which advises IDField(generated =
# false); `email`'s and `bio`'s `max_length`, the many-to-many's `symmetrical` and the array
# element's `max_length` are dropped with a marker each; an index declared on a PasswordField, which
# takes no `db_index`, is dropped with its marker instead of being written as `db_index=true` into a
# file that would refuse to load; and the model after them is still in the file. Each of the four
# drop arms (column, many-to-many, element, Meta index) aborted the import or wrote an unloadable
# file without its fix.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django options a PormG field does not take are dropped and reported (#1333)" begin
    source = """
from django.db import models
from django.contrib.postgres.fields import ArrayField

class Circuit(models.Model):
    circuitref = models.CharField(max_length=255, primary_key=True)

class Season(models.Model):
    points = models.IntegerField(primary_key=True)
    email = models.EmailField(max_length=320)
    bio = models.TextField(max_length=500, null=True)
    circuits = models.ManyToManyField(Circuit, symmetrical=False)
    tags = ArrayField(models.TextField(max_length=5))
    secret = models.PasswordField(max_length=128)

    class Meta:
        indexes = [models.Index(fields=['secret'])]

class Race(models.Model):
    name = models.CharField(max_length=255)
"""
    generated, config_key, db_dir_existed = import_django_source(source; output_file = "django_1333_unit.jl")
    try
        @test occursin("points = Models.IntegerField()", generated)
        @test occursin("# PormG: 'Season' declares its primary key on 'points'", generated)
        # `primary_key` gets no #1333 marker of its own: the lost-key marker above is the report.
        @test !occursin("declares `primary_key`", generated)
        @test occursin("email = Models.EmailField()", generated)
        @test occursin("# PormG: field 'email' on 'Season' declares `max_length`, which PormG's " *
                       "EmailField does not take — dropped.", generated)
        @test occursin("bio = Models.TextField(null=true)", generated)
        @test occursin("# PormG: field 'bio' on 'Season' declares `max_length`, which PormG's TextField", generated)
        @test occursin("an integer key as IDField(generated = false)", generated)
        @test occursin("# PormG: field 'circuits' on 'Season' declares `symmetrical`, which PormG's " *
                       "ManyToManyField does not take — dropped. Check the join table", generated)
        @test occursin("tags = Models.ArrayField(Models.TextField())", generated)
        @test occursin("# PormG: field 'tags' on 'Season' declares, on its ArrayField element, " *
                       "`max_length`, which PormG's TextField does not take", generated)
        @test occursin("secret = Models.PasswordField()", generated)
        @test !occursin("db_index=true", generated)
        @test occursin("'Season'.secret was dropped — that field type has no db_index option", generated)
        # The generated file loads: nothing in it is a keyword a constructor refuses.
        mod = Module(:Gen1333)
        Core.eval(mod, :(import PormG.Models))
        @test Base.include_string(mod, replace(generated, r"^module\s+\w+\s*\n"m => "", r"\nend\s*$" => "\n")) !== nothing
        @test occursin("\nRace::Models.ModelType = Models.Model(", generated)
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Django Importer: a rejected default's marker carries the whole reason (#1933)
# What: `models.DateTimeField(default="2009-02-30 14:00")` and `default="not a timestamp"` on an F1 race, which the
#   field's constructor refuses, so #342's retry drops the default and writes a `# PormG:` marker with the reason.
# Expected: the marker carries the constructor's refusal whole, ending with the timestamp grammar's own message, and
#   then the marker's tail sentence, with one period between them (the refusal's own, not a second one).
# Why: the reason was cut at 160 characters (`_one_line(…, 160)`), and #1932's timestamp refusals run to 210 and 300,
#   so the marker stopped in the middle of the sentence that says what PormG reads.
# ─────────────────────────────────────────────────────────────────────────────
@testset "Django importer: a rejected default's marker carries the whole reason (#1933)" begin
    source = """
from django.db import models

class Race(models.Model):
    name = models.CharField(max_length=255)
    start_at = models.DateTimeField(default="2009-02-30 14:00")
    finish_at = models.DateTimeField(default="not a timestamp")
"""
    generated, config_key, db_dir_existed = import_django_source(source; output_file = "reason_1933.jl")
    try
        plain = replace(generated, r"\e\[[0-9;]*m" => "")
        for (fld, msg) in (("start_at", PormG.Models._TS_FIELDS_MESSAGE), ("finish_at", PormG.Models._TS_SHAPE_MESSAGE))
            marker = match(Regex("# PormG: field '$(fld)' on 'Race' — `default` rejected and dropped: ([^\\n]*)"), plain)
            @test marker !== nothing
            marker === nothing && continue
            # The reason, then the marker's own `.` and sentence: the refusal is whole, not cut before its last word.
            # The refusal ends in its own period, which the marker drops for its own: one period, not `0-59..`.
            @test endswith(msg, '.')
            @test (fld, occursin(rstrip(msg, '.') * ". The column is real", marker.captures[1])) == (fld, true)
            @test (fld, occursin(".. The column", marker.captures[1])) == (fld, false)
            @test !occursin('…', marker.captures[1])
        end
    finally
        cleanup_import_test!(config_key, db_dir_existed)
    end
end
