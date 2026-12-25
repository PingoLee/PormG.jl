using Test
using PormG
using PormG.Models
using PormG.Migrations

import PormG: PormGModel
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct M2MMockPostgres <: PormG.PormGPostgres end

PormG.config["m2m_mock"] = PormG.Configuration.Settings(
  connections = M2MMockPostgres(),
  change_data = true,
  db_def_folder = "m2m_mock"
)

module ManyToManyUnitModels
import PormG
import PormG.Models

Driver = Models.Model("drivers",
  id = Models.IDField(),
  surname = Models.CharField(),
)

Driver_championship = Models.Model("driver_championships",
  id = Models.IDField(),
  name = Models.CharField(),
  drivers = Models.ManyToManyField(Driver, related_name="championships"),
)

Models.@models Driver Driver_championship
PormG.Models.set_models(@__MODULE__, "m2m_mock")
end

const M2M = ManyToManyUnitModels

# ─────────────────────────────────────────────────────────────────────────────
# #363 fixture: explicit `through=` models that declare a `db_table`.
#
# Every model here pins a physical table that differs from its logical name — the shape the Django
# importer produces for an app-labelled project (#345/#346) and the one a hand-written model gets
# from `db_table` (#59). No fixture in this file combined `through=` with `db_table` before, which is
# exactly why #363 survived: the two spellings were always equal, so a slot that confused them read
# as correct.
#
# TWO through models on purpose. `Membership` carries an extra column (`joined_year`) and
# `Enrolment` carries only the two foreign keys, so the mutator guard is tested on both arms rather
# than only on the one that refuses.
# ─────────────────────────────────────────────────────────────────────────────
module ManyToManyDbTableModels
  import PormG
  import PormG.Models

  Team = Models.Model("team", db_table = "racing_team",
    id = Models.IDField(),
    name = Models.CharField(),
  )

  Driver = Models.Model("driver", db_table = "racing_driver",
    id = Models.IDField(),
    surname = Models.CharField(),
    # A string forward reference, the documented form — `Membership` is declared below.
    teams = Models.ManyToManyField(Team, through = "Membership", related_name = "drivers"),
  )

  Membership = Models.Model("membership", db_table = "racing_membership",
    id = Models.IDField(),
    driver = Models.ForeignKey(Driver, on_delete = Models.CASCADE),
    team = Models.ForeignKey(Team, on_delete = Models.CASCADE),
    joined_year = Models.IntegerField(null = true),   # the extra column that locks the mutators
  )

  Squad = Models.Model("squad", db_table = "racing_squad",
    id = Models.IDField(),
    name = Models.CharField(),
  )

  Tester = Models.Model("tester", db_table = "racing_tester",
    id = Models.IDField(),
    surname = Models.CharField(),
    squads = Models.ManyToManyField(Squad, through = "Enrolment", related_name = "testers"),
  )

  Enrolment = Models.Model("enrolment", db_table = "racing_enrolment",
    id = Models.IDField(),
    tester = Models.ForeignKey(Tester, on_delete = Models.CASCADE),
    squad = Models.ForeignKey(Squad, on_delete = Models.CASCADE),
  )

  Models.@models Team Driver Membership Squad Tester Enrolment
  PormG.Models.set_models(@__MODULE__, "m2m_mock")
end

const M2MDBT = ManyToManyDbTableModels

# ─────────────────────────────────────────────────────────────────────────────
# #377 fixture: explicit `through=` models whose FOREIGN KEYS declare a `db_column`.
#
# The column-axis sibling of the block above. `db_table` is pinned here too, on purpose: that is the
# shape a Django import produces for a legacy schema (an app label AND `db_column=` on the FKs), and
# carrying both proves the two axes are independent rather than one accidentally covering the other.
#
# The FIELD names carry Django's `_id` suffix (`driver_id`, not `driver`) because that is exactly
# what `process_class_fields!` emits, and it is the pair that makes the bug visible: the field is
# `driver_id`, the column is `drv`, and every renderer used to reach for the former.
#
# TWO through models again, for the same reason as #363's fixture: `Contract` carries an extra
# column so the mutator guard is exercised on the arm that refuses, `Signing` carries only the two
# foreign keys so it is exercised on the arm that permits — and THAT arm is the one that regresses
# if `_m2m_has_extra_fields` is left reading the column slot.
# ─────────────────────────────────────────────────────────────────────────────
module ManyToManyDbColumnModels
  import PormG
  import PormG.Models

  Marque = Models.Model("marque", db_table = "racing_marque",
    id = Models.IDField(),
    name = Models.CharField(),
  )

  Pilot = Models.Model("pilot", db_table = "racing_pilot",
    id = Models.IDField(),
    surname = Models.CharField(),
    marques = Models.ManyToManyField(Marque, through = "Contract", related_name = "pilots"),
  )

  Contract = Models.Model("contract", db_table = "racing_contract",
    id = Models.IDField(),
    # Field `pilot_id` → column "plt"; field `marque_id` → column "mrq". Deliberately unlike the
    # field names in every character, not merely in case: SQLite compares identifiers
    # case-insensitively, so a case-only difference would address the same column and could not
    # discriminate a fixed tree from a broken one.
    pilot_id = Models.ForeignKey(Pilot, db_column = "plt", on_delete = Models.CASCADE),
    marque_id = Models.ForeignKey(Marque, db_column = "mrq", on_delete = Models.CASCADE),
    signed_year = Models.IntegerField(null = true),   # the extra column that locks the mutators
  )

  Livery = Models.Model("livery", db_table = "racing_livery",
    id = Models.IDField(),
    name = Models.CharField(),
  )

  Scout = Models.Model("scout", db_table = "racing_scout",
    id = Models.IDField(),
    surname = Models.CharField(),
    liveries = Models.ManyToManyField(Livery, through = "Signing", related_name = "scouts"),
  )

  Signing = Models.Model("signing", db_table = "racing_signing",
    id = Models.IDField(),
    scout_id = Models.ForeignKey(Scout, db_column = "sct", on_delete = Models.CASCADE),
    livery_id = Models.ForeignKey(Livery, db_column = "lvr", on_delete = Models.CASCADE),
  )

  Models.@models Marque Pilot Contract Livery Scout Signing
  PormG.Models.set_models(@__MODULE__, "m2m_mock")
end

const M2MDBC = ManyToManyDbColumnModels

@testset "ManyToManyField metadata and query generation" begin
  @test Models.is_many_to_many_field(M2M.Driver_championship.fields["drivers"])
  @test !("drivers" in M2M.Driver_championship.field_names)
  @test Models.has_many_to_many_accessor(M2M.Driver_championship, "drivers")
  @test Models.has_many_to_many_accessor(M2M.Driver, "championships")

  forward_query = M2M.Driver_championship.objects
  forward_query.filter("drivers__surname" => "Senna")
  forward_query.values("name")
  forward_query.distinct()   # #1002: a to-many filter alone is refused; distinct() collapses the repeats
  forward_inspection = forward_query.list(show_query=:dict)
  forward_sql = forward_inspection[:sql_text]

  @test occursin("INNER JOIN", forward_sql)
  @test occursin("driver_championships_drivers", forward_sql)
  @test occursin("driver_championships_id", forward_sql)
  @test occursin("drivers_id", forward_sql)
  @test forward_inspection[:parameters] == ["Senna"]

  reverse_query = M2M.Driver.objects
  reverse_query.filter("championships__name" => "World Drivers' Championship")
  reverse_query.values("surname")
  reverse_query.distinct()   # #1002
  reverse_inspection = reverse_query.list(show_query=:dict)
  reverse_sql = reverse_inspection[:sql_text]

  @test occursin("driver_championships_drivers", reverse_sql)
  @test occursin("driver_championships", reverse_sql)
  @test reverse_inspection[:parameters] == ["World Drivers' Championship"]

  manager_query = M2M.Driver_championship.drivers(1).all()
  manager_inspection = manager_query.list(show_query=:dict)
  manager_sql = manager_inspection[:sql_text]

  @test occursin("driver_championships_drivers", manager_sql)
  @test occursin("championships", manager_sql)
  @test manager_inspection[:parameters] == [1]
end

@testset "ManyToManyField migration synthesis" begin
  settings = PormG.Configuration.Settings(
    connections = M2MMockPostgres(),
    change_data = true,
  )

  current_schema = Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}(
    :driver => Dict{Symbol, Union{Bool, PormGModel}}(:model => M2M.Driver, :exist => false),
    :driver_championship => Dict{Symbol, Union{Bool, PormGModel}}(:model => M2M.Driver_championship, :exist => false),
  )

  plan = Migrations.get_migration_plan(PormGModel[], current_schema, M2MMockPostgres(), settings, interactive=false)

  @test haskey(plan, :driver_championships_drivers)

  source_sql = join(values(plan[:driver_championship]), "\n")
  @test !occursin("\"drivers\"", source_sql)

  through_sql = join(values(plan[:driver_championships_drivers]), "\n")
  @test occursin("CREATE TABLE", through_sql)
  @test occursin("driver_championships_id", through_sql)
  @test occursin("drivers_id", through_sql)
  @test occursin("CREATE UNIQUE INDEX", through_sql)
end

# ─────────────────────────────────────────────────────────────────────────────
# ManyToManyField migration synthesis: `strip_many_to_many_fields` returns a physical-only clone
# Every model in `current_schema` passes through this helper before the planner diffs it
# (`get_migration_plan` → `synthesize_many_to_many_through_models`, first loop), because a
# ManyToManyField owns no column and must never reach CREATE TABLE. So it owes two things: rebuild
# `fields`/`field_names` filtered, and carry the untouched slots onto the clone the planner then
# works from — `name`, `related_objects`, `_module`, `connect_key` and `cache`. The one carried
# slot with a proven downstream reader is `cache`: `declared_composites`
# (`src/migrations/column_spec.jl`) pulls `cache.unique_constraints` off this returned model, so
# dropping the copy silently deletes every user-declared UniqueConstraint from the CREATE TABLE plan
# — a regression `test_unique_constraints.jl` catches and this file's assertions below also trip.
# It must also leave its input alone: that input is the user's live registered model, which the
# session treats as immutable shared schema state (`deepcopy` SHARES it, #157).
# The function had no direct test until #299 removed the dead `verbose_name` slot from its copy list.
# ─────────────────────────────────────────────────────────────────────────────
@testset "strip_many_to_many_fields returns a physical-only clone" begin
  source = M2M.Driver_championship

  # Preconditions — plus one explicit vacuity note. Without these, assertions below would pass
  # vacuously: a "preserved" connect_key proves nothing if both sides are `nothing`.
  @test haskey(source.fields, "drivers")      # there IS a M2M field to drop
  @test source._module !== nothing            # set_models ran, so the carried slots hold real values
  @test source.connect_key !== nothing
  # The relation cache is populated. This slot is query-builder state, NOT something the planner
  # reads — planner code touches only `many_to_many_auto`, `unique_constraints` and `index`.
  @test !isempty(source.cache.many_to_many)
  # This model's `related_objects` is EMPTY: nothing points an FK at `driver_championships`, and a
  # M2M installs its reverse accessor on the *related* model (`src/Models.jl:1733`), i.e. on `Driver`.
  # So any `related_objects` assertion here would pass vacuously — the honest carry-over check for
  # that slot is on the `Driver` side below, and this precondition is what says so out loud.
  @test isempty(source.related_objects)
  names_before = copy(source.field_names)

  stripped = Models.strip_many_to_many_fields(source)

  # ── The M2M field is dropped from `fields` (an `identity` implementation fails right here) ──
  @test !haskey(stripped.fields, "drivers")
  @test haskey(stripped.fields, "id")
  @test haskey(stripped.fields, "name")
  @test length(stripped.fields) == length(source.fields) - 1

  # ── `field_names` holds exactly the physical columns ──
  # It never contained "drivers" to begin with (`Model(...)` excludes M2M at construction), so this
  # pins the invariant, not the drop; the drop itself is exercised on a dirty input further down.
  @test Set(stripped.field_names) == Set(["id", "name"])
  @test all(n -> haskey(stripped.fields, n), stripped.field_names)

  # ── Every remaining slot is carried onto the clone ──
  @test stripped.name == "driver_championships"
  @test stripped._module === source._module
  @test stripped.connect_key === source.connect_key
  # `copy(model.cache)` copies each slot's container one level (#1687): the relation table is the
  # stripped model's own, holding the SAME relations — which is why the relation still resolves off
  # the stripped model even though the field that declared it is gone. Before #1687 the cache was a
  # `Dict` of `Dict`s and its shallow copy SHARED the inner tables; with a typed slot that is always
  # present, sharing would let a relation registered on the live model after the copy appear on the
  # clone. (The through table itself does NOT depend on this: the second loop of
  # `synthesize_many_to_many_through_models` rebuilds it from the ORIGINAL unstripped model and sets
  # `cache.many_to_many_auto` on a freshly-built through model. Nor does `declared_composites`.)
  @test stripped.cache.many_to_many !== source.cache.many_to_many
  @test stripped.cache.many_to_many == source.cache.many_to_many
  @test Models.get_many_to_many_relation(stripped, "drivers") ===
        Models.get_many_to_many_relation(source, "drivers")

  # ── It is a clone: distinct model, distinct containers ──
  # `related_objects` is deliberately absent here — empty on this model, so `!==` would hold for any
  # freshly-allocated Dict and prove nothing. It is checked on the populated `Driver` side below.
  @test stripped !== source
  @test stripped.fields !== source.fields
  @test stripped.field_names !== source.field_names
  @test stripped.cache !== source.cache      # a ModelCache of its own, with its own containers (above)

  # ── …and the live input is untouched ──
  @test sort(collect(keys(source.fields))) == ["drivers", "id", "name"]
  @test source.field_names == names_before

  # ── The target side: no M2M field of its own, but the reverse accessor must survive the copy ──
  # `Driver` holds the reverse relation in `related_objects["championships"]` rather than in `cache`,
  # so this is the only place the `related_objects` copy can be checked non-vacuously. Nothing under
  # `src/migrations/` reads `related_objects` today; this pins the clone's fidelity, so a caller that
  # keeps hold of a stripped model still resolves the same reverse accessor as the original.
  driver_stripped = Models.strip_many_to_many_fields(M2M.Driver)
  @test haskey(M2M.Driver.related_objects, "championships")             # precondition
  @test driver_stripped.related_objects !== M2M.Driver.related_objects  # copied container…
  @test driver_stripped.related_objects["championships"] ===
        M2M.Driver.related_objects["championships"]                     # …sharing the relation object
  @test Models.has_many_to_many_accessor(driver_stripped, "championships")
  @test Set(driver_stripped.field_names) == Set(["id", "surname"])      # nothing to drop on this side
  @test driver_stripped._module === M2M.Driver._module

  # ── The `field_names` filter itself, on an input only a hand-built model can produce ──
  # The filter keeps a name by membership in the SURVIVING `fields`, it does not re-test the field
  # type. No production path puts a M2M name into `field_names` (`Model(...)` and `add_field!` both
  # exclude it), so without this synthetic input the filter itself is never exercised: every
  # `field_names` *content* assertion above holds just as well for a function that drops the filter
  # and copies `field_names` verbatim. This is the assertion that catches that.
  dirty = Models.ModelType(
    name = "dirty_championships",
    fields = copy(source.fields),
    field_names = ["id", "drivers", "name"],
  )
  dirty_stripped = Models.strip_many_to_many_fields(dirty)
  @test dirty_stripped.field_names == ["id", "name"]    # dropped in place, surrounding order kept
  @test !haskey(dirty_stripped.fields, "drivers")
  @test dirty.field_names == ["id", "drivers", "name"]  # the input is still untouched
end

@testset "add_field! ManyToManyField registration" begin
  orphan = Models.Model("orphan_team",
    id = Models.IDField(),
    name = Models.CharField(),
  )
  target = Models.Model("orphan_driver",
    id = Models.IDField(),
    surname = Models.CharField(),
  )

  @test_throws PormG.ModelDefinitionError Models.add_field!(
    orphan,
    :drivers,
    Models.ManyToManyField(target, related_name="teams"),
  )
  @test !haskey(orphan.fields, "drivers")
end

# ─────────────────────────────────────────────────────────────────────────────
# BUG-2 regression: add must return `nothing` consistently regardless of whether
# the targets list is empty or non-empty.
# ─────────────────────────────────────────────────────────────────────────────
@testset "add return type consistency (BUG-2)" begin
  # Construct a mock manager for Driver_championship (auto-through, no extra fields)
  rel = Models.get_many_to_many_relation(M2M.Driver_championship, "drivers")
  manager = PormG.QueryBuilder.ManyToManyManager(
    M2M.Driver_championship,
    M2M.Driver,
    rel,
    1,
  )

  # Empty add must return nothing (was returning 0 before the fix)
  result_empty = PormG.QueryBuilder.add(manager)
  @test result_empty === nothing
  @test result_empty isa Nothing

  # A non-empty add also returns nothing (consistent return type).
  # We cannot actually execute the INSERT on a mock connection, but we verify the
  # early-return path of the empty branch so both branches share the same type.
  result_empty_vec = PormG.QueryBuilder.add(manager, Integer[])
  @test result_empty_vec === nothing
end

# Detach a registered model from its module, keeping everything else. Severing `_module` cuts EVERY
# module-reflection route at once, which is the hostile input for the guard below.
function _m2m_detach_module(model::PormGModel)
  return Models.ModelType(
    name = model.name,
    db_table = Models.model_has_db_table(model) ? Models.model_table_name(model) : nothing,
    fields = model.fields,
    field_names = model.field_names,
    related_objects = model.related_objects,
    connect_key = model.connect_key,
    _module = nothing,
    cache = Models.ModelCache(),
  )
end

# ─────────────────────────────────────────────────────────────────────────────
# The extra-fields mutator guard is STRUCTURAL, not reflective (#363).
#
# `_m2m_has_extra_fields` decides whether `add`/`remove`/`clear`/`set` may write to the through table
# at all. It used to answer by re-resolving the through model out of the owner's module by name and
# reading a `QueryBuildError` as "not registered ⇒ auto-generated ⇒ safe" — fail-OPEN: every way the
# lookup could miss silently unlocked the mutators on a table with columns PormG cannot fill.
#
# This replaces the old BUG-3 testset, whose premise (only swallow `QueryBuildError`) died with the
# try/catch. Worth recording why that testset was weaker than it looked: its `BadBindingModule`
# defined `drivers_championships_drivers`, but the real auto table is `driver_championships_drivers`
# (singular `driver`), so the "binding exists but is not a model" path it claimed to exercise was
# never reached — resolution failed at the name scan instead. It passed for the wrong reason, which
# is the standing hazard of pinning a reflective mechanism rather than the property it should have.
#
# The property, now that the relation carries the through model itself: the answer does not depend on
# module state at all. Every case below runs with `_module = nothing`.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the extra-fields mutator guard is structural, not reflective (#363)" begin
  # ── The money assertion. Explicit `through=` + an extra column + a `db_table`, with no module to
  # reflect through. Pre-#363 this returned `false` on the function's first line and the mutators
  # went through, writing rows with `joined_year` unset.
  rel_extras = Models.get_many_to_many_relation(M2MDBT.Driver, "teams")
  severed_driver = _m2m_detach_module(M2MDBT.Driver)
  mgr_extras = PormG.QueryBuilder.ManyToManyManager(severed_driver, M2MDBT.Team, rel_extras, 1)
  @test PormG.QueryBuilder._m2m_has_extra_fields(mgr_extras) == true

  # All four mutators refuse, and they refuse BEFORE touching the connection: the guard is the first
  # statement in each, ahead of `_m2m_target_ids`/`_with_m2m_connection`. That ordering is what makes the
  # refusal testable without a database, so it is asserted rather than assumed.
  @test_throws PormG.QueryBuildError PormG.QueryBuilder.add(mgr_extras)
  @test_throws PormG.QueryBuildError PormG.QueryBuilder.remove(mgr_extras)
  @test_throws PormG.QueryBuildError PormG.QueryBuilder.clear(mgr_extras)
  @test_throws PormG.QueryBuildError PormG.QueryBuilder.set(mgr_extras)

  # ── Negative control 1: the guard did not simply become "always true". An explicit `through=` whose
  # model carries ONLY the two foreign keys still permits the mutators, `db_table` and all.
  rel_plain = Models.get_many_to_many_relation(M2MDBT.Tester, "squads")
  mgr_plain = PormG.QueryBuilder.ManyToManyManager(
    _m2m_detach_module(M2MDBT.Tester), M2MDBT.Squad, rel_plain, 1)
  @test PormG.QueryBuilder._m2m_has_extra_fields(mgr_plain) == false

  # ── #377: the arm that a column-axis fix breaks if it is done in ONE slot. `Signing` carries only
  # the two foreign keys, so the mutators must stay open — but both of those keys declare a
  # `db_column`, so a guard reading `owner_column`/`related_column` would match neither field name,
  # count both foreign keys as "extra", and lock a relation that Django and PormG both permit.
  # The guard reads `owner_field`/`related_field` for exactly this reason.
  rel_dbcol_plain = Models.get_many_to_many_relation(M2MDBC.Scout, "liveries")
  @test rel_dbcol_plain.owner_field != rel_dbcol_plain.owner_column      # the two axes really differ
  mgr_dbcol_plain = PormG.QueryBuilder.ManyToManyManager(
    _m2m_detach_module(M2MDBC.Scout), M2MDBC.Livery, rel_dbcol_plain, 1)
  @test PormG.QueryBuilder._m2m_has_extra_fields(mgr_dbcol_plain) == false

  # ...and the guard did not become "always false" on the db_column path either: `Contract` adds
  # `signed_year` on top of two renamed foreign keys, and still refuses.
  rel_dbcol_extras = Models.get_many_to_many_relation(M2MDBC.Pilot, "marques")
  mgr_dbcol_extras = PormG.QueryBuilder.ManyToManyManager(
    _m2m_detach_module(M2MDBC.Pilot), M2MDBC.Marque, rel_dbcol_extras, 1)
  @test PormG.QueryBuilder._m2m_has_extra_fields(mgr_dbcol_extras) == true
  @test_throws PormG.QueryBuildError PormG.QueryBuilder.add(mgr_dbcol_extras)

  # ── Negative control 2: the auto-generated join table. `through_model_resolved === nothing` is the
  # signal, and the answer is a fact about how the planner builds that table (`id` + the two FKs),
  # not a lookup that failed.
  rel_auto = Models.get_many_to_many_relation(M2M.Driver_championship, "drivers")
  @test rel_auto.through_model_resolved === nothing
  mgr_auto = PormG.QueryBuilder.ManyToManyManager(
    _m2m_detach_module(M2M.Driver_championship), M2M.Driver, rel_auto, 1)
  @test PormG.QueryBuilder._m2m_has_extra_fields(mgr_auto) == false
end

# ─────────────────────────────────────────────────────────────────────────────
# `_find_model_binding_name`'s `uppercasefirst` fallback is load-bearing (#343).
#
# The fallback looks like dead defensive code — an identity scan that already walked the module,
# followed by a guess. #343 deleted it for a throw on exactly that reading, and the whole 6118-test
# suite stayed green, because nothing exercised the shape that needs it. This is that test.
#
# The shape: a model declared in one module and pulled into the REGISTERING module with `using`.
# `names(mod; all=true, imported=true)` does not list `using`-brought bindings (only explicitly
# `import`ed ones), so the identity scan misses — but `isdefined`/`getfield` do reach them, and
# `_resolve_m2m_side_model` tests `isdefined`. So the binding resolves and the layout works.
#
# Deleting the fallback breaks it QUIETLY: the injected `__init__` in `Utils.jl` and the Revise
# callback both swallow a `set_models` throw, so the symptom is "no models registered at all", not an
# error anyone can read. That is why this is pinned by a test and not only by a comment.
# ─────────────────────────────────────────────────────────────────────────────
# #354 → #1602: a module's models are the ones it DECLARES (`Models.@models`); nothing scans its names.
# A model the module reaches through `using` is registered by listing it in the declaration, which
# also records its exact binding (`Grand_PRIX`, the mixed-case spelling no guess can produce). The
# fixtures below declare their `using`-scoped targets; the third module does not, and its target stays
# unregistered.
module UsingScopedSharedModels
  import PormG
  import PormG.Models
  export Uschampionship
  Uschampionship = Models.Model("uschampionship",
    id = Models.IDField(),
    full_name = Models.CharField(),
  )
end

module UsingScopedAppModels
  import PormG
  import PormG.Models
  # `using`, NOT `import` — this is the entire point of the fixture.
  using ..UsingScopedSharedModels

  Usdriver = Models.Model("usdriver",
    id = Models.IDField(),
    surname = Models.CharField(),
    championships = Models.ManyToManyField(Uschampionship, related_name = "drivers"),
  )
  Models.@models Usdriver Uschampionship
  PormG.Models.set_models(@__MODULE__, "m2m_mock")
end

module UsingScopedMixedCaseSharedModels
  import PormG
  import PormG.Models
  export Grand_PRIX
  Grand_PRIX = Models.Model("grand_prix",
    id = Models.IDField(),
    code = Models.CharField(),
  )
end

module UsingScopedMixedCaseAppModels
  import PormG
  import PormG.Models
  # `using`, NOT `import` — testing mixed-case using-scoped model visibility (#354).
  using ..UsingScopedMixedCaseSharedModels

  UsUser = Models.Model("ususer",
    id = Models.IDField(),
    name = Models.CharField(),
    grands_prix = Models.ManyToManyField(Grand_PRIX, related_name = "users"),
  )
  Models.@models UsUser Grand_PRIX
  PormG.Models.set_models(@__MODULE__, "m2m_mock")
end

module UsingScopedUndeclaredSharedModels
  import PormG
  import PormG.Models
  export Usconstructor
  Usconstructor = Models.Model("usconstructor", id = Models.IDField())
end

module UsingScopedUndeclaredAppModels
  import PormG
  import PormG.Models
  using ..UsingScopedUndeclaredSharedModels
  Usteam = Models.Model("usteam", id = Models.IDField())
  Models.@models Usteam
end

@testset "a using-scoped model the module declares is registered there (#354, #1602)" begin
  # `names(...; imported = true)` never lists it — the reason the scan needed a second pass.
  @test !(:Uschampionship in names(UsingScopedAppModels; all=true, imported=true))
  @test Models.get_all_models(UsingScopedAppModels; symbol = true) == [:Usdriver, :Uschampionship]
  @test UsingScopedSharedModels.Uschampionship._module === UsingScopedAppModels
  @test UsingScopedSharedModels.Uschampionship.connect_key == "m2m_mock"

  rel = Models.get_many_to_many_relation(UsingScopedAppModels.Usdriver, "championships")
  @test rel.related_binding == "Uschampionship"
  @test rel.related_model_resolved === UsingScopedSharedModels.Uschampionship   # #1601
end

@testset "a declared using-scoped model with a mixed-case binding records it exactly (#354, #1602)" begin
  @test !(:Grand_PRIX in names(UsingScopedMixedCaseAppModels; all=true, imported=true))
  all_models = Models.get_all_models(UsingScopedMixedCaseAppModels)
  @test any(m -> m === UsingScopedMixedCaseSharedModels.Grand_PRIX, all_models)
  @test UsingScopedMixedCaseSharedModels.Grand_PRIX._module === UsingScopedMixedCaseAppModels
  @test UsingScopedMixedCaseSharedModels.Grand_PRIX.connect_key == "m2m_mock"

  # The exact binding, from the declaration — not the lossy "Grand_prix" guess.
  rel = Models.get_many_to_many_relation(UsingScopedMixedCaseAppModels.UsUser, "grands_prix")
  @test rel.related_binding == "Grand_PRIX"
  @test rel.related_model_resolved === UsingScopedMixedCaseSharedModels.Grand_PRIX   # #1601
end

@testset "a using-scoped model the module does not declare is not its model (#1602)" begin
  @test isdefined(UsingScopedUndeclaredAppModels, :Usconstructor)
  @test Models.get_all_models(UsingScopedUndeclaredAppModels; symbol = true) == [:Usteam]
end

# What it tests: registration refuses a relation whose target model object no registered models module
#   declares — here a `using`-scoped model the registering module does not list — naming the target and
#   both fixes; and a `to` string that names no declared model, naming the declared bindings. No SQL.
# Why it matters: #354's half-registered model (a reverse accessor and no connection) and the
#   `uppercasefirst` binding guess are gone; the failure is at `set_models`, not at the first query.
@testset "registration refuses a relation target no registered module declares (#354, #1601)" begin
  mod = Module(:UsingScopedRefused)
  Core.eval(mod, :(import PormG; import PormG.Models; using ..UsingScopedUndeclaredSharedModels))
  Core.eval(mod, :(Ustrack = Models.Model("ustrack", id = Models.IDField(),
    builder = Models.ForeignKey(Usconstructor, pk_field = "id", on_delete = "CASCADE"))))
  Core.eval(mod, :(Models.@models Ustrack))
  err = try Base.invokelatest(Models.set_models, mod, "m2m_mock"); nothing catch e; e end
  @test err isa PormG.ModelDefinitionError
  @test occursin("\"usconstructor\", which no registered models module declares", err.msg)
  @test occursin("Models.@models", err.msg)

  typo = Module(:M2MTypoTarget)
  Core.eval(typo, :(import PormG; import PormG.Models))
  Core.eval(typo, :(Usgrid = Models.Model("usgrid", id = Models.IDField(),
    slots = Models.ManyToManyField("Nosuchmodel", related_name = "grids"))))
  Core.eval(typo, :(Models.@models Usgrid))
  err = try Base.invokelatest(Models.set_models, typo, "m2m_mock"); nothing catch e; e end
  @test err isa PormG.ModelDefinitionError
  @test occursin("Nosuchmodel", err.msg) && occursin("Usgrid", err.msg)
end

# ─────────────────────────────────────────────────────────────────────────────
# BUG-1 documentation: PormGModel.getproperty struct-field guard is intentional.
# The `sym in fieldnames(typeof(m))` branch must stay BEFORE the M2M check because
# has_many_to_many_accessor() itself accesses m.cache and m.related_objects, which
# would recurse infinitely if those went through getproperty again.
# The `fieldnames` branch is itself why an M2M accessor cannot shadow a struct field —
# a struct field always wins there, whatever the accessor is called. (This used to be
# attributed to format_fild_name rejecting such names; that was never the mechanism, and
# since #317 that function rewrites nothing.)
# This testset confirms both struct fields AND M2M accessors remain reachable.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PormGModel.getproperty: struct fields and M2M accessors coexist (BUG-1)" begin
  # Struct fields accessible via getproperty (goes through struct-field guard)
  @test M2M.Driver_championship.name == "driver_championships"
  # `AbstractDict`, not `Dict`: `fields` is an `OrderedDict` since #544, and `OrderedDict` is not a
  # `Dict` subtype. What this line pins is that `.fields` resolves to the STRUCT FIELD rather than
  # an M2M accessor — the container type is incidental to that.
  @test M2M.Driver_championship.fields isa AbstractDict
  @test M2M.Driver_championship.cache isa Models.ModelCache   # internal struct field, not M2M

  # M2M accessors (forward direction) reachable (sym not in fieldnames → M2M branch)
  @test Models.has_many_to_many_accessor(M2M.Driver_championship, "drivers")
  desc_fwd = M2M.Driver_championship.drivers
  @test desc_fwd isa PormG.QueryBuilder.ManyToManyDescriptor
  @test desc_fwd.accessor == "drivers"

  # M2M accessors (reverse direction) reachable on the related model
  @test Models.has_many_to_many_accessor(M2M.Driver, "championships")
  desc_rev = M2M.Driver.championships
  @test desc_rev isa PormG.QueryBuilder.ManyToManyDescriptor
  @test desc_rev.accessor == "championships"
end

# ─────────────────────────────────────────────────────────────────────────────
# Regression (#108, now guaranteed by #186): the ModelType getproperty override dispatches M2M
# accessors via has_many_to_many_accessor(m, …), which reads m.cache / m.related_objects. When fields
# were `<: PormGModel`, a FIELD object hit that method and re-entered getproperty on its absent `.cache`,
# recursing forever (a StackOverflowError on ANY absent-property access to a field). #108 papered over it
# with a `hasfield(…, :cache/:related_objects)` guard; #186 removed the root cause — a field is no longer
# a PormGModel, so it never reaches this method and uses Julia's default getproperty (clean getfield/
# FieldError). This testset pins that the StackOverflow stays impossible.
# ─────────────────────────────────────────────────────────────────────────────
@testset "PormGModel.getproperty: absent property on a field object doesn't recurse (#108)" begin
  # A field object. Since #186, PormGField is a SIBLING of PormGModel (not a subtype), so a field no
  # longer satisfies ::PormGModel and never reaches PormGModel/ModelType getproperty at all.
  cf = Models.CharField(max_length = 5)

  # #186 regression: a field is NOT a model. This is now what makes the #108 StackOverflow impossible —
  # field property access uses Julia's default getproperty, not the ModelType M2M-accessor path.
  @test !(cf isa PormG.PormGModel)
  @test cf isa PormG.PormGField

  # Real attribute access still works.
  @test cf.max_length == 5

  # Absent property on a FIELD object must raise a clean FieldError. Pre-fix this recursed
  # through the M2M branch and blew the stack (StackOverflowError, not FieldError).
  field_err = try
    getproperty(cf, :nonexistent_xyz)
    nothing
  catch e
    e
  end
  @test field_err isa FieldError   # the #108 regression signal (was StackOverflowError)

  # ModelType still raises a clean FieldError on an absent property too (it HAS
  # cache/related_objects, so it was never affected — assert it to pin the guard's discrimination).
  model_err = try
    getproperty(M2M.Driver_championship, :nonexistent_xyz)
    nothing
  catch e
    e
  end
  @test model_err isa FieldError

  # Positive control: the guard did NOT break real M2M accessor dispatch.
  @test M2M.Driver_championship.drivers isa PormG.QueryBuilder.ManyToManyDescriptor
end

# ─────────────────────────────────────────────────────────────────────────────
# #65: a ManyToManyRelation now carries the two sides as resolved model objects,
# populated wherever a relation is built (`_relation_from_many_to_many`), and swapped
# in the reverse relation. `ManyToManyUnitModels` above already ran `set_models`, so the
# relations are fully wired. This completes the "resolve every lazy reference once"
# guarantee for M2M; the query builder doesn't consume the slots yet (that is #68/#41).
# ─────────────────────────────────────────────────────────────────────────────
@testset "ManyToManyRelation carries resolved model slots (#65)" begin
  # Forward relation (owner = Driver_championship, related = Driver), from the owner's cache.
  fwd = Models.get_many_to_many_relation(M2M.Driver_championship, "drivers")
  @test fwd.owner_model_resolved === M2M.Driver_championship
  @test fwd.related_model_resolved === M2M.Driver

  # Reverse relation (stored on the related model under the inverse accessor) — slots swapped
  # to match the swapped string fields, so each side still names its own model.
  rev = Models.get_many_to_many_relation(M2M.Driver, "championships")
  @test rev.reverse
  @test rev.owner_model_resolved === M2M.Driver
  @test rev.related_model_resolved === M2M.Driver_championship

  # deepcopy SHARES the resolved slots instead of cloning the related-model graph, and this is
  # REQUIRED for correctness: a resolved model carries a `_module::Module`, and Julia cannot deepcopy
  # a Module — so without sharing, deep-copying a relation (e.g. via deepcopy(model.related_objects))
  # would throw "deepcopy of Modules not supported".
  #
  # The sharing comes from the `ModelType` deepcopy hook (#157), NOT from a hook on this struct.
  # #65 shipped a hand-written `deepcopy_internal(::ManyToManyRelation, …)`; #157 later made it
  # redundant (a relation is immutable, so Base rebuilds one whose every field is `===` the
  # original's once the model slots share), and #343 removed it. These assertions are unchanged and
  # still hold — they now pin the DEFAULT behavior, which is the point.
  fwd_copy = deepcopy(fwd)
  @test fwd_copy.owner_model_resolved === M2M.Driver_championship  # same object (===), not a clone
  @test fwd_copy.related_model_resolved === M2M.Driver
  @test fwd_copy.field_name == fwd.field_name                      # value fields still deep-copied

  # #363's `through_model_resolved` is a third resolved slot and rides the same hook — checked here
  # rather than given its own `deepcopy_internal`, which is what #343's comment asks of a new slot.
  through_rel = Models.get_many_to_many_relation(M2MDBT.Driver, "teams")
  @test deepcopy(through_rel).through_model_resolved === M2MDBT.Membership

  # A relation-bearing model whose own fields are all scalar (Driver is the M2M target) still
  # deep-copies cleanly — its related_objects reverse relation routes through the same override.
  # Guards that adding the resolved slots did not regress model deepcopy for such models.
  dc_driver = deepcopy(M2M.Driver)
  @test Models.get_many_to_many_relation(dc_driver, "championships").related_model_resolved === M2M.Driver_championship
end

# ─────────────────────────────────────────────────────────────────────────────
# #345: the derived join COLUMN follows the logical model name, and that name is
# now un-prefixed.
#
# CHARACTERIZATION test, not a regression test for #345: it pins behaviour of
# `_many_to_many_column_name` / `_many_to_many_table_name`, which #345 does not
# modify, so it passes against the pre-#345 tree too. It earns its place because
# #345 changes what `model.name` CONTAINS, which makes this derivation newly
# load-bearing and its output DDL-visible — the assertion that the column follows
# `name` and not `db_table` is the one a future refactor would break. The
# discriminating test for #345's own M2M behaviour is the importer round-trip in
# `test_import_django_models.jl`.
#
# `_many_to_many_table_name` strips `django_prefix` (via `get_model_name`) but
# `_many_to_many_column_name` never did — it reads `model.name` raw. So a model
# named `myapp_pit_lane` derived the column `myapp_pit_lane_id` while Django's real
# through-table column is `pit_lane_id`: PormG queried a column that did not exist.
# After #345 the importer emits `Model("pit_lane", db_table = "myapp_pit_lane")`, and
# the derivation lands on Django's spelling. This pins that the column follows
# `name` (the logical handle) and NOT `db_table` (the physical table).
# ─────────────────────────────────────────────────────────────────────────────
@testset "ManyToMany join columns follow the logical name, not db_table (#345)" begin
  no_prefix = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true)

  # The post-#345 shape: logical name un-prefixed, physical table pinned.
  post = Models.Model("pit_lane", db_table = "myapp_pit_lane", id = Models.IDField())
  @test Models._many_to_many_column_name(post, "id") == "pit_lane_id"   # == Django's column

  # The pre-#345 shape, for contrast: prefix fused into the name.
  pre = Models.Model("myapp_pit_lane", id = Models.IDField())
  @test Models._many_to_many_column_name(pre, "id") == "myapp_pit_lane_id"

  # The derived join TABLE reads the logical name too, so it is unchanged by the move — with the
  # prefix out of `name`, `get_model_name`'s strip is simply a no-op on the same string.
  m2m = Models.ManyToManyField("Pit_lane")
  @test Models._many_to_many_table_name(post, "lanes", m2m, no_prefix) == "pit_lane_lanes"
  prefixed = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true,
                                          django_prefix = "myapp")
  @test Models._many_to_many_table_name(post, "lanes", m2m, prefixed) == "pit_lane_lanes"

  # ...which is exactly why the importer pins `db_table` on the field: PormG's derivation is
  # `<logical model>_<field>`, Django's is `<the owning model's table>_<field>` (its `opts.db_table`,
  # which is `<app>_<model>` only by default and follows `Meta.db_table` otherwise), and only a pin
  # reconciles them.
  pinned = Models.ManyToManyField("Pit_lane", db_table = "myapp_pitwall_lanes")
  @test Models._many_to_many_table_name(post, "lanes", pinned, prefixed) == "myapp_pitwall_lanes"
end

# ─────────────────────────────────────────────────────────────────────────────
# #363: an explicit `through=` model's `db_table` IS the join table.
#
# `ManyToManyRelation` recorded the through model's LOGICAL name and six of its seven readers
# rendered that string as a table — the four manager mutators and both through-side slots of
# `_insert_many_to_many_joins`. So `Model("membership", db_table = "racing_membership")` produced a
# relation addressing `membership`, and every read and every write hit a table that does not exist.
#
# The slot is now `through_table` and is always physical; the model it used to stand in for is
# recorded separately. This is the discriminating test: it asserts the recorded value AND the
# rendered SQL, in both directions, because `_reverse_many_to_many_relation` is its own code path.
# ─────────────────────────────────────────────────────────────────────────────
@testset "explicit through= records the physical table, not the logical name (#363)" begin
  # Precondition — without it every assertion below would pass vacuously on a fixture whose logical
  # and physical spellings happen to agree, which is the condition that hid this bug for so long.
  @test M2MDBT.Membership.name == "membership"
  @test Models.model_table_name(M2MDBT.Membership) == "racing_membership"

  fwd = Models.get_many_to_many_relation(M2MDBT.Driver, "teams")
  @test fwd.through_table == "racing_membership"          # was "membership" — the bug
  @test fwd.through_model_resolved === M2MDBT.Membership

  # The reverse relation is built by a separate function and stores the swapped sides. The through
  # table is NOT a side — one join table serves both directions — so it must be carried unchanged.
  rev = Models.get_many_to_many_relation(M2MDBT.Team, "drivers")
  @test rev.reverse
  @test rev.through_table == "racing_membership"
  @test rev.through_model_resolved === M2MDBT.Membership

  # ── The half only SQL can prove. Note the shape of the negative assertion: a bare
  # `occursin("membership", sql)` is vacuous here because "racing_membership" contains it, and a
  # bare `!occursin("membership", sql)` can never pass. Both spellings must be tested as quoted
  # identifiers, which is how every table reaches the rendered statement.
  fwd_sql = M2MDBT.Driver.objects.filter(
      "teams__name" => "Renault"
    ).values(
      "surname"
    ).distinct().list(show_query=:dict)[:sql_text]   # #1002: distinct() — a to-many filter alone is refused
  @test occursin("\"racing_membership\"", fwd_sql)
  @test !occursin("\"membership\"", fwd_sql)
  # The two sides join through it, so their physical tables are in the statement too (#59).
  @test occursin("\"racing_driver\"", fwd_sql)
  @test occursin("\"racing_team\"", fwd_sql)

  rev_sql = M2MDBT.Team.objects.filter(
      "drivers__surname" => "Senna"
    ).values(
      "name"
    ).distinct().list(show_query=:dict)[:sql_text]
  @test occursin("\"racing_membership\"", rev_sql)
  @test !occursin("\"membership\"", rev_sql)
end

# ─────────────────────────────────────────────────────────────────────────────
# #377: a `through=` model's foreign keys resolve their `db_column` into the join columns.
#
# `_infer_through_field` returns the through model's FIELD name, and the relation rendered that name
# straight into SQL. It equals the physical column exactly when the field declares no `db_column`,
# which is every fixture that existed before this one — so the slot read as correct while a legacy
# schema (or any Django import carrying `db_column=`) joined and wrote against a column that is not
# there. The relation now records both axes; this asserts the recorded pair AND the rendered SQL, in
# both directions, because `_reverse_many_to_many_relation` is its own code path.
# ─────────────────────────────────────────────────────────────────────────────
@testset "explicit through= resolves the FK db_column into the join column (#377)" begin
  # Preconditions. Without them every assertion below passes vacuously on a fixture whose field names
  # and columns agree — the condition that hid this bug behind every earlier `through=` test.
  @test Models.model_column(M2MDBC.Contract, "pilot_id") == "plt"
  @test Models.model_column(M2MDBC.Contract, "marque_id") == "mrq"
  @test haskey(M2MDBC.Contract.fields, "pilot_id")     # the FIELD really is spelled with `_id`
  @test !haskey(M2MDBC.Contract.fields, "plt")         # ...and the column is not a field at all

  fwd = Models.get_many_to_many_relation(M2MDBC.Pilot, "marques")
  @test fwd.owner_column == "plt"          # was "pilot_id" — the bug
  @test fwd.related_column == "mrq"        # was "marque_id"
  # The field axis is kept, not discarded: it is what `_m2m_has_extra_fields` reads, and what
  # `through_model.fields` is keyed on.
  @test fwd.owner_field == "pilot_id"
  @test fwd.related_field == "marque_id"
  # The table axis (#363) is untouched by this — the two overrides are independent.
  @test fwd.through_table == "racing_contract"

  # The reverse relation is built by its own function; BOTH pairs must follow their side across the
  # flip. A fix that swapped only the columns would leave the mutator guard reading the wrong end.
  rev = Models.get_many_to_many_relation(M2MDBC.Marque, "pilots")
  @test rev.reverse
  @test rev.owner_column == "mrq"
  @test rev.related_column == "plt"
  @test rev.owner_field == "marque_id"
  @test rev.related_field == "pilot_id"

  # ── The half only SQL can prove. Both spellings are asserted as QUOTED identifiers: a bare
  # `occursin("plt", sql)` would be satisfied by any substring, and the field name `pilot_id` is not
  # a substring of anything else here, so the negative assertion is the one that fails pre-fix.
  fwd_sql = M2MDBC.Pilot.objects.filter(
      "marques__name" => "Renault"
    ).values(
      "surname"
    ).distinct().list(show_query=:dict)[:sql_text]   # #1002: distinct() — a to-many filter alone is refused
  @test occursin("\"plt\"", fwd_sql)
  @test occursin("\"mrq\"", fwd_sql)
  @test !occursin("\"pilot_id\"", fwd_sql)
  @test !occursin("\"marque_id\"", fwd_sql)
  # Both join legs really are present, so the assertions above are about the keys and not about a
  # query that silently lost its joins.
  @test occursin("\"racing_contract\"", fwd_sql)
  @test occursin("\"racing_marque\"", fwd_sql)

  rev_sql = M2MDBC.Marque.objects.filter(
      "pilots__surname" => "Senna"
    ).values(
      "name"
    ).distinct().list(show_query=:dict)[:sql_text]
  @test occursin("\"plt\"", rev_sql)
  @test occursin("\"mrq\"", rev_sql)
  @test !occursin("\"pilot_id\"", rev_sql)
  @test !occursin("\"marque_id\"", rev_sql)
end

# ─────────────────────────────────────────────────────────────────────────────
# #377: a `source_field` / `target_field` pin is a FIELD name, and resolves like an inferred one.
#
# The pin is the only route to the join columns on a self-relation, where `_infer_through_field`
# refuses to guess (#364) — so leaving it unresolved would have fixed the inferred case and left the
# one case that CANNOT use inference still broken. Django reads `through_fields` the same way:
# `_get_m2m_attr` matches each entry against the through FK's `name`, then returns its `column`.
#
# The second half pins the refusal for a pin that names no field. It used to surface as a bare
# `KeyError` from `through_model.fields[…]`, naming neither model nor field — and it is now the
# likeliest mistake anyone will make here, because pinning the COLUMN name was the documented
# workaround for #377 before this commit removed the need for it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a source_field/target_field pin is a field name and resolves its db_column (#377)" begin
  settings = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true)

  # Pinned to the FIELD names, on a through model whose FKs both rename their column. Identical
  # output to the inferred path — the pin selects WHICH foreign key, it does not bypass resolution.
  pinned = Models._relation_from_many_to_many(
    M2MDBC.Pilot, "Pilot", "marques",
    Models.ManyToManyField(M2MDBC.Marque, through = M2MDBC.Contract,
                           source_field = "pilot_id", target_field = "marque_id"),
    M2MDBC.Marque, "Marque", settings)
  @test pinned.owner_column == "plt"
  @test pinned.related_column == "mrq"
  @test pinned.owner_field == "pilot_id"
  @test pinned.related_field == "marque_id"

  # A pin naming the COLUMN is refused, and the message says which model, which option, which pin,
  # and what it could have written instead.
  err = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    M2MDBC.Pilot, "Pilot", "marques",
    Models.ManyToManyField(M2MDBC.Marque, through = M2MDBC.Contract,
                           source_field = "plt", target_field = "marque_id"),
    M2MDBC.Marque, "Marque", settings)
  @test occursin("source_field", err.value.msg)
  @test occursin("plt", err.value.msg)
  @test occursin("contract", err.value.msg)          # the through model, by name
  # The suggestion is scoped to the end that was pinned: `source_field` stands for the owner side, so
  # only the through model's foreign keys TO that side are offered. Listing `marque_id` here would
  # suggest a key that this option cannot legally take.
  @test occursin("pilot_id", err.value.msg)
  @test !occursin("marque_id", err.value.msg)

  # The target side is guarded too, and reports ITS option rather than the source one.
  err2 = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    M2MDBC.Pilot, "Pilot", "marques",
    Models.ManyToManyField(M2MDBC.Marque, through = M2MDBC.Contract,
                           source_field = "pilot_id", target_field = "mrq"),
    M2MDBC.Marque, "Marque", settings)
  @test occursin("target_field", err2.value.msg)
  @test !occursin("source_field", err2.value.msg)

  # A pin naming a real field that is NOT a foreign key. `haskey` alone accepts this, and it then
  # died a line later on `sIntegerField` having no `pk_field` — a raw `FieldError`, not a
  # `PormGError`, naming neither model nor field.
  err3 = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    M2MDBC.Pilot, "Pilot", "marques",
    Models.ManyToManyField(M2MDBC.Marque, through = M2MDBC.Contract,
                           source_field = "signed_year", target_field = "marque_id"),
    M2MDBC.Marque, "Marque", settings)
  @test occursin("not a foreign key", err3.value.msg)
  @test occursin("signed_year", err3.value.msg)
  @test occursin("pilot_id", err3.value.msg)         # the key it could have named

  # ── The one that never failed at all: BOTH ends pinned to real foreign keys, but to each other's
  # side. Existence holds for both, so a `haskey`-only guard builds a relation with the join keys
  # swapped — SQL that executes and silently returns the wrong rows. Django refuses it as
  # `fields.E339`; so does PormG now.
  err4 = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    M2MDBC.Pilot, "Pilot", "marques",
    Models.ManyToManyField(M2MDBC.Marque, through = M2MDBC.Contract,
                           source_field = "marque_id", target_field = "pilot_id"),
    M2MDBC.Marque, "Marque", settings)
  @test occursin("not a foreign key to pilot", err4.value.msg)

  # ...and the check is per-END, not "is it any foreign key": `pilot_id` is a perfectly good pin for
  # the SOURCE side and is refused only when offered as the target.
  @test Models._relation_from_many_to_many(
    M2MDBC.Pilot, "Pilot", "marques",
    Models.ManyToManyField(M2MDBC.Marque, through = M2MDBC.Contract,
                           source_field = "pilot_id", target_field = "marque_id"),
    M2MDBC.Marque, "Marque", settings).owner_field == "pilot_id"
end

# ─────────────────────────────────────────────────────────────────────────────
# #377: a pin is still honoured when the through model's foreign keys are UNRESOLVED.
#
# The per-end check (`fields.E339`) asks whether the pinned field points at this end's model, and a
# `String` `.to` cannot answer that: it holds the target's Julia BINDING, and case-folding a binding
# back to a model name only works while the binding is `uppercasefirst(model.name)` — the flaw #388
# closed elsewhere. `Driver = Model("drivers", …)` breaks it, and that is this file's own house
# idiom (see `M2M` at the top). Whether a through model's keys are still strings at this point
# depends on where its binding sorts in `set_models`' registration loop, so a strict test here would
# accept or refuse the SAME models file across a rename.
#
# It is also the wrong direction to fail: `_infer_through_field` already refuses this shape, and
# pinning is the documented rescue for exactly that. The pin path is therefore lenient about what it
# cannot verify — while the E338 half, which catches the common slip, still fires.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a pin survives an unresolved through-model foreign key (#377)" begin
  settings = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true)

  # Singular binding, PLURAL model name — so `format_model_name("Driver") != "drivers"` and the
  # string comparison cannot match. This is the precondition; without it the test is vacuous.
  team = Models.Model("teams", id = Models.IDField(), name = Models.CharField())
  driver = Models.Model("drivers", id = Models.IDField(), surname = Models.CharField())
  membership = Models.Model("membership",
    id = Models.IDField(),
    driver = Models.ForeignKey("Driver", on_delete = Models.CASCADE),
    team = Models.ForeignKey("Team", on_delete = Models.CASCADE),
  )
  @test membership.fields["driver"].to isa String        # genuinely unresolved
  @test Models.format_model_name("Driver") != driver.name # ...and unrecoverable by case fold

  pinned = Models._relation_from_many_to_many(
    driver, "Driver", "teams",
    Models.ManyToManyField(team, through = membership, source_field = "driver", target_field = "team"),
    team, "Team", settings)
  @test pinned.owner_field == "driver"
  @test pinned.related_field == "team"
  @test pinned.owner_column == "driver"
  @test pinned.related_column == "team"

  # The leniency is scoped to the UNVERIFIABLE case. With the same models resolved, the per-end check
  # is live again and a pin naming the wrong side is refused — so this is not a blanket opt-out.
  resolved_through = Models.Model("membership_resolved",
    id = Models.IDField(),
    driver = Models.ForeignKey(driver, on_delete = Models.CASCADE),
    team = Models.ForeignKey(team, on_delete = Models.CASCADE),
  )
  @test resolved_through.fields["driver"].to isa PormGModel
  err = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    driver, "Driver", "teams",
    Models.ManyToManyField(team, through = resolved_through,
                           source_field = "team", target_field = "team"),
    team, "Team", settings)
  @test occursin("not a foreign key to drivers", err.value.msg)
  # And the suggestion never contradicts the refusal: it lists the key that WOULD have worked rather
  # than claiming there is none. Asserted as the WHOLE clause — a bare `occursin("driver", ...)` is
  # vacuous here, because the owner model is itself named `drivers` and every branch of the message
  # interpolates it, including the "no foreign key at all" branch this is meant to exclude.
  @test occursin("Foreign keys to drivers: driver", err.value.msg)
  @test !occursin("no foreign key to drivers at all", err.value.msg)

  # ── The cost of the leniency, pinned so it is a decision rather than an accident. With `.to`
  # unresolved the per-end check cannot be made, so a SWAPPED pin — the mistake E339 exists to catch
  # — is accepted here. That is the same behavior as before #377 (the pin path never consulted `.to`
  # at all), and refusing instead is exactly what broke a working pin during review. The guard
  # resumes the moment the reference resolves, which the `err` case above proves.
  #
  # Whoever "hardens" this back into a fail-closed check should have to delete this assertion first.
  swapped = Models._relation_from_many_to_many(
    driver, "Driver", "teams",
    Models.ManyToManyField(team, through = membership, source_field = "team", target_field = "driver"),
    team, "Team", settings)
  @test swapped.owner_field == "team"
  @test swapped.related_field == "driver"
end

# ─────────────────────────────────────────────────────────────────────────────
# #377: two DISTINCT through fields that collide on one `db_column` are refused, with the remedy
# that actually applies.
#
# The fail-closed guard on the resolved pair (#364) newly sees this case, because before #377 it
# compared field names and two different fields never collided. Its original message — "set
# source_field and target_field to distinct names" — is the wrong advice here: the NAMES are
# distinct, the columns are not, and no pin can fix a `db_column` clash.
# ─────────────────────────────────────────────────────────────────────────────
@testset "two through fields colliding on one db_column are refused with the right remedy (#377)" begin
  settings = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true)

  marque = Models.Model("collide_marque", id = Models.IDField(), name = Models.CharField())
  pilot = Models.Model("collide_pilot", id = Models.IDField(), surname = Models.CharField())
  clash = Models.Model("collide_contract",
    id = Models.IDField(),
    pilot_id = Models.ForeignKey(pilot, db_column = "shared", on_delete = Models.CASCADE),
    marque_id = Models.ForeignKey(marque, db_column = "shared", on_delete = Models.CASCADE),
  )

  err = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    pilot, "Collide_pilot", "marques",
    Models.ManyToManyField(marque, through = clash),
    marque, "Collide_marque", settings)
  @test occursin("shared", err.value.msg)
  @test occursin("both map to that column", err.value.msg)
  @test occursin("db_column", err.value.msg)
  # NOT the pin advice — the two names are already distinct, so re-pinning cannot help.
  @test !occursin("distinct names", err.value.msg)

  # The original remedy is still the one given when the two ends really do name ONE field, which is
  # what the #364 guard was written for.
  same = Models.Model("collide_same", id = Models.IDField(), name = Models.CharField())
  err_same = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    same, "Collide_same", "peers",
    Models.ManyToManyField(same, source_field = "peer_id", target_field = "peer_id"),
    same, "Collide_same", settings)
  @test occursin("distinct names", err_same.value.msg)
end

# ─────────────────────────────────────────────────────────────────────────────
# #1207 fixture: a hand-written `through=` ManyToMany on a model whose name ends in `_`, no pins.
#
# `Driver_` is the shape Django allows with a warning (models.E023) and a hand-written file can carry
# too. Its derived auto-path column is `driver__id`, a name `set_models` refuses because of the `__`.
# The `through` path never uses that name, since its join keys are the through model's own foreign
# keys, so it must not fail on it either.
# ─────────────────────────────────────────────────────────────────────────────
module ManyToManyUnderscoreThroughModels
  import PormG
  import PormG.Models

  Circuit = Models.Model(id = Models.IDField(), name = Models.CharField(max_length = 40))
  Driver_ = Models.Model(id = Models.IDField(),
    tracks = Models.ManyToManyField("Circuit", through = "Visit", related_name = "driver"))
  Visit = Models.Model(id = Models.IDField(),
    driver_id = Models.ForeignKey("Driver_", pk_field = "id", on_delete = Models.CASCADE, related_name = "visits"),
    circuit_id = Models.ForeignKey("Circuit", pk_field = "id", on_delete = Models.CASCADE, related_name = "visits"))
  Models.@models Circuit Driver_ Visit
  # `set_models` runs inside the testset below, so a regression is a test error, not a file abort.
end

const M2MUND = ManyToManyUnderscoreThroughModels

# What it tests: an unpinned `through=` ManyToMany on `Driver_` loads, and its ends come from the
# through model's foreign keys. Expected: `owner_field = "driver_id"`, `related_field = "circuit_id"`,
# columns equal to the fields (no `db_column`). Why: `_relation_from_many_to_many` derived
# `driver__id` before it checked `through`, and that derivation threw, so the module above failed to
# load unless both ends were pinned. Control: the AUTO path on the same model still refuses, because
# there the derived name is the join-table column and it is not a valid field name.
@testset "an unpinned through= ManyToMany on a model named Driver_ loads (#1207)" begin
  PormG.Models.set_models(M2MUND, "m2m_mock")
  rel = Models.get_many_to_many_relation(M2MUND.Driver_, "tracks")
  @test rel.owner_field == "driver_id"
  @test rel.related_field == "circuit_id"
  @test rel.owner_column == "driver_id"
  @test rel.related_column == "circuit_id"
  @test rel.through_model_resolved === M2MUND.Visit

  settings = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true)
  err = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    M2MUND.Driver_, "Driver_", "laps",
    Models.ManyToManyField(M2MUND.Circuit),
    M2MUND.Circuit, "Circuit", settings)
  @test occursin("driver__id", err.value.msg)
end

# ─────────────────────────────────────────────────────────────────────────────
# #363 did not disturb the AUTO-derived path.
#
# That path already stored a physical name (`_many_to_many_table_name` returns `field.db_table`
# verbatim when the field pins one), so the fix had to leave it byte-identical. This matters beyond
# tidiness: `synthesize_many_to_many_through_models` builds the join table's name AND its unique
# index from this slot, so a value that shifted by even one character would make `makemigrations`
# propose dropping a live index and creating a differently-named twin.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the auto-derived through table is unchanged by #363" begin
  auto = Models.get_many_to_many_relation(M2M.Driver_championship, "drivers")
  @test auto.through_table == "driver_championships_drivers"
  @test auto.through_model_resolved === nothing          # the "no through model" tag

  # #377 left this path byte-identical too, and the two axes COLLAPSE here rather than merely
  # agreeing by luck: `synthesize_many_to_many_through_models` builds the join table from these
  # strings, so the field name IS the column and there is no `db_column` to resolve. That matters for
  # the same reason as the table name above — the unique index is derived from these slots, so a
  # value that shifted would make `makemigrations` propose dropping a live index.
  @test auto.owner_field == auto.owner_column
  @test auto.related_field == auto.related_column
  @test auto.owner_column == "driver_championships_id"
  @test auto.related_column == "drivers_id"

  # A field-level `db_table` pin still wins on the auto path — it names the synthesized join table,
  # and it must NOT be confused with a through MODEL's `db_table` (#345, and the note in
  # `docs/src/schema_conventions.md`).
  owner = Models.Model("pit_lane", db_table = "myapp_pit_lane", id = Models.IDField())
  target = Models.Model("region", db_table = "myapp_region", id = Models.IDField())
  pinned = Models.ManyToManyField(target, db_table = "myapp_pitwall_lanes")
  pinned_rel = Models._relation_from_many_to_many(
    owner, "Pit_lane", "lanes", pinned, target, "Region",
    PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true),
    model_map = Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}(),
  )
  @test pinned_rel.through_table == "myapp_pitwall_lanes"
  @test pinned_rel.through_model_resolved === nothing
end

# ─────────────────────────────────────────────────────────────────────────────
# CHARACTERIZATION test, not a #363 regression test — it passes against the pre-#363 tree too, and
# saying so is the point. `synthesize_many_to_many_through_models` skips every relation that declares
# `through=` (`field.through === nothing || continue`), so it never constructs one and never reads
# the slot #363 changed; the planned table name comes from `model_table_name` (#59), which was
# already correct. Nothing here can go red on the bug.
#
# It earns its place as the no-churn pin on the OTHER side of that `continue`. #363 rewrote what
# `_relation_from_many_to_many` returns, and this loop consumes that return value to name both the
# auto join table and its unique index — so this fixes the planner's output for the explicit path
# while that rewrite lands.
#
# What the two `!haskey` assertions guard is narrower than "someone deletes the gate": deleting it
# does not reach them at all. `through_key` would become `Symbol(model_table_name(Membership))` —
# already in `expanded` from the first loop, with no `many_to_many_auto` cache — so
# `synthesize_many_to_many_through_models` throws `ModelDefinitionError` and the testset fails by
# erroring out. The assertions catch the quieter regression: the explicit branch starting to derive
# an auto table name ALONGSIDE the real through model, which plans a phantom table instead of
# throwing.
# ─────────────────────────────────────────────────────────────────────────────
@testset "an explicit through= model is planned as itself, not as a synthesized join table" begin
  settings = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true)

  # Keyed by PHYSICAL table, which is how the planner keys both sides of its diff (#59).
  current_schema = Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}(
    :racing_driver     => Dict{Symbol, Union{Bool, PormGModel}}(:model => M2MDBT.Driver,     :exist => false),
    :racing_team       => Dict{Symbol, Union{Bool, PormGModel}}(:model => M2MDBT.Team,       :exist => false),
    :racing_membership => Dict{Symbol, Union{Bool, PormGModel}}(:model => M2MDBT.Membership, :exist => false),
  )

  plan = Migrations.get_migration_plan(PormGModel[], current_schema, M2MMockPostgres(), settings, interactive=false)

  @test haskey(plan, :racing_membership)
  through_sql = join(values(plan[:racing_membership]), "\n")
  @test occursin("CREATE TABLE", through_sql)
  @test occursin("racing_membership", through_sql)

  # No auto join table was synthesized alongside it: the through model IS the join table.
  @test !haskey(plan, :driver_teams)
  @test !haskey(plan, :racing_driver_teams)

  # And the M2M field still owns no column on the source table.
  source_sql = join(values(plan[:racing_driver]), "\n")
  @test !occursin("\"teams\"", source_sql)
end

# ─────────────────────────────────────────────────────────────────────────────
# #364 fixture: SELF-referential ManyToManyFields.
#
# Both ends of the relation resolve to one model, which is the case where PormG's ordinary
# `<model>_<pk>` derivation produces the SAME string twice. Registered through `set_models` so the
# join-rendering testset below has a real `_module` to resolve bindings against — the derivation
# testsets call `_relation_from_many_to_many` directly and do not need it.
#
# `Teammate` carries the default `id` primary key (the Django-identical case) and `Rival` a `ref_code`
# one, so both spellings the fix has to produce are fixtured.
# ─────────────────────────────────────────────────────────────────────────────
module ManyToManySelfModels
import PormG
import PormG.Models

Teammate = Models.Model("teammate",
  id = Models.IDField(),
  driverref = Models.CharField(),
  teammates = Models.ManyToManyField("Teammate", related_name="teammate_of"),
)

Rival = Models.Model("rival",
  ref_code = Models.CharField(primary_key=true),
  rivals = Models.ManyToManyField("Rival", related_name="rival_of"),
)

Models.@models Teammate Rival
PormG.Models.set_models(@__MODULE__, "m2m_mock")
end

const M2MSELF = ManyToManySelfModels

# ─────────────────────────────────────────────────────────────────────────────
# ManyToManyField (#364): a self-referential relation derives `from_`/`to_`-prefixed join columns.
# Both ends resolve to the same model, so the plain `<model>_<pk>` rule derives one string twice and
# the join table ends up with a single endpoint column. Django prefixes the ends for exactly this
# reason; PormG keeps its own `<model>_<pk>` STEM rather than Django's hardcoded `_id`, so the two
# agree whenever the primary key is `id` and diverge intentionally when it is not.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a self-referential ManyToManyField derives from_/to_ join columns (#364)" begin
  settings = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true)

  # --- The plain `id` case: byte-identical to Django's from_driver_id / to_driver_id -------------
  driver = Models.Model("driver", id = Models.IDField(), surname = Models.CharField())
  field = Models.ManyToManyField("Driver")
  rel = Models._relation_from_many_to_many(driver, "Driver", "teammates", field, driver, "Driver", settings)

  @test rel.owner_column == "from_driver_id"
  @test rel.related_column == "to_driver_id"
  # The property that actually matters, stated directly rather than implied by the two above.
  @test rel.owner_column != rel.related_column
  # The through TABLE name never carried the collision and is untouched by any of this.
  @test rel.through_table == "driver_teammates"

  # --- A non-`id` primary key keeps PormG's stem ------------------------------------------------
  # Django would spell both ends `_id` regardless; PormG addresses the column its own migration
  # planner creates, which follows the pk field name.
  ref_code = Models.Model("wheelman", ref_code = Models.CharField(primary_key=true))
  ref_code_rel = Models._relation_from_many_to_many(
    ref_code, "Wheelman", "partners", Models.ManyToManyField("Wheelman"), ref_code, "Wheelman", settings)
  @test ref_code_rel.owner_column == "from_wheelman_ref_code"
  @test ref_code_rel.related_column == "to_wheelman_ref_code"

  # --- Explicit pins still win, on both sides ---------------------------------------------------
  pinned = Models.ManyToManyField("Driver", source_field="left_id", target_field="right_id")
  pinned_rel = Models._relation_from_many_to_many(driver, "Driver", "teammates", pinned, driver, "Driver", settings)
  @test pinned_rel.owner_column == "left_id"
  @test pinned_rel.related_column == "right_id"

  # --- Pinning ONE side leaves the other on the plain derivation ---------------------------------
  # Deliberate, and the reason the branch is gated on "neither pinned" rather than applied per side:
  # `source_field = "mentor_id"` already yields the valid pair mentor_id / driver_id today, and
  # deriving `to_driver_id` for the unpinned half would rewrite a schema that works.
  half = Models.ManyToManyField("Driver", source_field="mentor_id")
  half_rel = Models._relation_from_many_to_many(driver, "Driver", "teammates", half, driver, "Driver", settings)
  @test half_rel.owner_column == "mentor_id"
  @test half_rel.related_column == "driver_id"

  # --- A NON-self relation is completely unaffected ---------------------------------------------
  # The guard against "fixing" this by prefixing every m2m column.
  sponsor = Models.Model("sponsor", id = Models.IDField())
  plain_rel = Models._relation_from_many_to_many(
    driver, "Driver", "sponsors", Models.ManyToManyField(sponsor), sponsor, "Sponsor", settings)
  @test plain_rel.owner_column == "driver_id"
  @test plain_rel.related_column == "sponsor_id"
end

# ─────────────────────────────────────────────────────────────────────────────
# ManyToManyField (#364): the synthesized through table carries THREE columns, not two.
# This is the assertion that catches the real damage. `synthesize_many_to_many_through_models` builds
# the through model from a `Dict{Symbol, Any}` keyed on the two join column names, so when they were
# equal the duplicate key resolved last-wins and the table was planned with `id` plus ONE endpoint —
# silently, with a unique index over the same column twice. Counting the fields is what fails on the
# bug; asserting the two names alone would not, because the Dict collapse happens downstream of them.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a self-referential ManyToManyField synthesizes a three-column through table (#364)" begin
  settings = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true)

  current_schema = Dict{Symbol, Dict{Symbol, Union{Bool, PormGModel}}}(
    :teammate => Dict{Symbol, Union{Bool, PormGModel}}(:model => M2MSELF.Teammate, :exist => false),
  )

  expanded = Models.synthesize_many_to_many_through_models(current_schema, settings)
  @test haskey(expanded, :teammate_teammates)

  through = expanded[:teammate_teammates][:model]
  # `id` + BOTH endpoints. On the bug this was ["id", "teammate_id"] — length 2.
  @test length(through.fields) == 3
  @test sort(collect(keys(through.fields))) == ["from_teammate_id", "id", "to_teammate_id"]

  # The unique index names both columns, so it is a real composite constraint rather than the same
  # column repeated (which capped each row at a single link).
  auto = through.cache.many_to_many_auto
  @test auto.owner_column == "from_teammate_id"
  @test auto.related_column == "to_teammate_id"
  @test auto.unique_index == "teammate_teammates_from_teammate_id_to_teammate_id_uniq"

  # And it reaches the emitted DDL, not just the cache.
  plan = Migrations.get_migration_plan(PormGModel[], current_schema, M2MMockPostgres(), settings, interactive=false)
  through_sql = join(values(plan[:teammate_teammates]), "\n")
  @test occursin("CREATE TABLE", through_sql)
  @test occursin("from_teammate_id", through_sql)
  @test occursin("to_teammate_id", through_sql)
  @test occursin("CREATE UNIQUE INDEX", through_sql)
  # The source table gains no column of its own for the relation.
  @test !occursin("\"teammates\"", join(values(plan[:teammate]), "\n"))
end

# ─────────────────────────────────────────────────────────────────────────────
# ManyToManyField (#364): two join columns resolving to one name is refused, not planned.
# The derivation can no longer produce a colliding pair on its own, so what reaches this guard is
# what a user wrote — both sides pinned to one name, or one side pinned to the string the other
# derives. Fail-closed: every downstream consumer (the through model's field Dict, the unique index,
# both join legs, the manager mutators) assumes the two name different columns.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a ManyToManyField whose ends resolve to one column is refused (#364)" begin
  settings = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true)
  driver = Models.Model("driver", id = Models.IDField())

  # Both sides pinned to the same name.
  both = Models.ManyToManyField("Driver", source_field="link_id", target_field="link_id")
  err = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    driver, "Driver", "teammates", both, driver, "Driver", settings)
  @test occursin("link_id", err.value.msg)
  @test occursin("source_field", err.value.msg)

  # One side pinned to exactly what the other derives — the residue the "neither pinned" gate leaves.
  # The cause is asserted, not just the type: `ModelDefinitionError` is this file's catch-all (some
  # two dozen throw sites in `Models.jl`), so a future validator firing earlier on the same input
  # would keep a type-only assertion green with THIS guard deleted.
  collide = Models.ManyToManyField("Driver", source_field="driver_id")
  collide_err = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    driver, "Driver", "teammates", collide, driver, "Driver", settings)
  @test occursin("cannot carry the same column twice", collide_err.value.msg)

  # The guard sits AFTER the `through` block, so the explicit path is covered too — there
  # `source_field`/`target_field` bypass `_infer_through_field` entirely.
  #
  # A SELF-relation through model, so both ends are legitimately the same model. That is what makes
  # this arm reach the guard at all: since #377 a pin must be a foreign key to the side it stands
  # for, so pinning both ends to one key across DIFFERENT models is caught earlier and more
  # precisely (asserted below). Here both keys point at `driver`, both pins are individually valid,
  # and the collision is the only thing left to catch — a stricter version of what this arm always
  # meant to test.
  rivalry = Models.Model("rivalry",
    id = Models.IDField(),
    challenger = Models.ForeignKey(driver, on_delete=Models.CASCADE),
    defender = Models.ForeignKey(driver, on_delete=Models.CASCADE),
  )
  through_collide = Models.ManyToManyField(driver, through=rivalry,
                                           source_field="challenger", target_field="challenger")
  through_err = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    driver, "Driver", "rivals", through_collide, driver, "Driver", settings)
  @test occursin("cannot carry the same column twice", through_err.value.msg)
  # WHICH remedy, not just the shared prefix: one field named twice is the "distinct names" branch,
  # and asserting it here keeps this arm self-contained rather than leaning on the #377 testset.
  @test occursin("distinct names", through_err.value.msg)

  # The shape this arm used to use — one pin naming a foreign key to the OTHER side — is now refused
  # before the guard is reached, by the per-end pin check (#377). Pinned here so the two rules stay
  # distinguishable: a future change that collapsed them would leave the assertion above green while
  # silently widening what the pin check accepts.
  target = Models.Model("team", id = Models.IDField())
  through_model = Models.Model("membership",
    id = Models.IDField(),
    driver = Models.ForeignKey(driver, on_delete=Models.CASCADE),
    team = Models.ForeignKey(target, on_delete=Models.CASCADE),
  )
  wrong_side = Models.ManyToManyField(target, through=through_model,
                                      source_field="driver", target_field="driver")
  wrong_err = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    driver, "Driver", "teams", wrong_side, target, "Team", settings)
  @test occursin("not a foreign key to team", wrong_err.value.msg)
  @test !occursin("cannot carry the same column twice", wrong_err.value.msg)
end

# ─────────────────────────────────────────────────────────────────────────────
# ManyToManyField (#364): on a self-relation the reverse accessor may not collide with a field.
# The two accessors for a self-relation land on ONE model but in two different dicts — the forward in
# `model.cache.many_to_many`, the reverse in `related_objects` — so the pre-existing duplicate
# `related_name` check cannot see a collision between them. Since every reader resolves the cache (and
# the join builder resolves `fields`) FIRST, an equal name leaves the reverse relation permanently
# shadowed, and the manager then traverses the join table backwards while reporting no error at all.
# Same silent-collapse class as the column bug this issue is about, one dict over.
# ─────────────────────────────────────────────────────────────────────────────
# #1601: the registrar resolves a target against the declared set and reads each side's binding from
# it, which `set_models` records; these testsets call the registrar directly, so they do both by hand.
function _m2m_declare!(mod::Module, bindings::Symbol...)
  Core.eval(mod, Models._model_set_declaration(collect(bindings)))
  for b in bindings
    Base.invokelatest(getglobal, mod, b)._module = mod
  end
  return mod
end

@testset "a self-referential ManyToMany refuses a reverse accessor that shadows a field (#364)" begin
  settings = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true)

  # `related_name` equal to the m2m field's OWN name — the natural spelling for a relation a user
  # thinks of as symmetric, and the one the docs steer toward by recommending `related_name`.
  shadow_module = Module(:M2MShadowSelf)
  Core.eval(shadow_module, :(import PormG; import PormG.Models))
  Core.eval(shadow_module, :(Teammate = Models.Model("teammate_shadow",
    id = Models.IDField(),
    driverref = Models.CharField(),
    teammates = Models.ManyToManyField("Teammate", related_name="teammates"),
  )))
  _m2m_declare!(shadow_module, :Teammate)
  shadow = Core.eval(shadow_module, :(Teammate))
  err = @test_throws PormG.ModelDefinitionError Models._register_many_to_many_relation!(
    shadow_module, settings, shadow, "teammates", shadow.fields["teammates"])
  @test occursin("self-referential", err.value.msg)
  @test occursin("related_name", err.value.msg)

  # Any OTHER field name shadows it identically, because the join builder resolves a field before a
  # reverse accessor — so the guard checks `model.fields`, not just the m2m field's own name.
  other_module = Module(:M2MShadowOther)
  Core.eval(other_module, :(import PormG; import PormG.Models))
  Core.eval(other_module, :(Teammate = Models.Model("teammate_shadow2",
    id = Models.IDField(),
    driverref = Models.CharField(),
    teammates = Models.ManyToManyField("Teammate", related_name="driverref"),
  )))
  _m2m_declare!(other_module, :Teammate)
  other = Core.eval(other_module, :(Teammate))
  other_err = @test_throws PormG.ModelDefinitionError Models._register_many_to_many_relation!(
    other_module, settings, other, "teammates", other.fields["teammates"])
  # This case covers the WIDENED half of the guard, so it is the one where a masquerading
  # `ModelDefinitionError` from somewhere else would hide the most. Assert the cause, and that the
  # message names BOTH ends of the collision (#396) rather than the model twice.
  @test occursin("is a FIELD of that model", other_err.value.msg)
  @test occursin("teammate_shadow2.teammates", other_err.value.msg)
  @test occursin("teammate_shadow2.driverref", other_err.value.msg)

  # A DISTINCT related_name registers both ends, and they stay distinguishable. This is the
  # assertion that keeps the guard from being over-broad.
  @test Models.get_many_to_many_relation(M2MSELF.Teammate, "teammates").reverse == false
  @test M2MSELF.Teammate.related_objects["teammate_of"].reverse == true

  # A NON-self relation is untouched when the name does not exist ON THE TARGET: a `related_name`
  # matching a field on the OWNER is not a collision at all, because the reverse accessor is
  # installed on the target.
  #
  # `chassis` exists on the owner and NOT on the target, deliberately — that is what makes this the
  # negative control rather than a blessed shadow. #364 shipped the check gated behind
  # `_same_model_reference`, so the cross-model half was pre-existing and out of its scope; #396
  # replaced the gate with `haskey(related_model.fields, …)` on every registration path, and the
  # positive cross-model case is asserted immediately below.
  sponsor = Models.Model("shadow_sponsor", id = Models.IDField(), name = Models.CharField())
  cross_module = Module(:M2MShadowCross)
  Core.eval(cross_module, :(import PormG; import PormG.Models))
  Core.eval(cross_module, :(Sponsor = $sponsor))
  Core.eval(cross_module, :(Racer = Models.Model("shadow_racer",
    id = Models.IDField(),
    chassis = Models.CharField(),
    sponsors = Models.ManyToManyField(Sponsor, related_name="chassis"),
  )))
  _m2m_declare!(cross_module, :Sponsor, :Racer)
  racer = Core.eval(cross_module, :(Racer))
  @test !haskey(sponsor.fields, "chassis")   # precondition: not a shadow on the target either
  @test Models._register_many_to_many_relation!(
    cross_module, settings, racer, "sponsors", racer.fields["sponsors"]) === nothing
  # And the reverse accessor it installed is genuinely reachable.
  @test sponsor.related_objects["chassis"] isa Models.ManyToManyRelation

  # The positive cross-model case #364 deliberately left open and #396 closes: a `related_name` that
  # names a field ON THE TARGET registers cleanly and is then permanently unreachable, because
  # `_build_row_join` resolves a field before a reverse accessor at every hop. Now refused.
  shadow_target = Models.Model("shadow_target", id = Models.IDField(), name = Models.CharField())
  target_module = Module(:M2MShadowTarget)
  Core.eval(target_module, :(import PormG; import PormG.Models))
  Core.eval(target_module, :(Sponsor = $shadow_target))
  Core.eval(target_module, :(Racer = Models.Model("shadow_racer2",
    id = Models.IDField(),
    sponsors = Models.ManyToManyField(Sponsor, related_name="name"),
  )))
  _m2m_declare!(target_module, :Sponsor, :Racer)
  target_racer = Core.eval(target_module, :(Racer))
  target_err = @test_throws PormG.ModelDefinitionError Models._register_many_to_many_relation!(
    target_module, settings, target_racer, "sponsors", target_racer.fields["sponsors"])
  @test occursin("is a FIELD of that model", target_err.value.msg)
  @test occursin("shadow_racer2.sponsors", target_err.value.msg)
  @test occursin("shadow_target.name", target_err.value.msg)
  # Not misreported as self-referential — the two ends are on different models.
  @test !occursin("self-referential", target_err.value.msg)
end

# ─────────────────────────────────────────────────────────────────────────────
# ManyToManyField (#364): a self-relation renders a correct self-join in BOTH directions.
# Asserting the two column names differ passes for any two distinct strings — it cannot tell whether
# the join builder puts them on the right legs. This renders the SQL instead: the base table appears
# twice under DIFFERENT aliases with the through table between them, the forward direction leaves on
# `from_` and arrives on `to_`, and the reverse direction swaps exactly those two.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a self-referential ManyToMany renders a correct self-join both ways (#364)" begin
  # --- Forward: the field's own accessor ---------------------------------------------------------
  forward = M2MSELF.Teammate.objects
  forward.filter("teammates__driverref" => "senna")
  forward.values("driverref")
  forward.distinct()   # #1002: a to-many filter alone is refused; the joins below are unchanged
  forward_sql = inspect_query(forward)[:sql_text]

  @test occursin("FROM \"teammate\" as \"Tb\"", forward_sql)
  @test occursin("\"teammate_teammates\" AS \"Tb_1\" ON \"Tb\".\"id\" = \"Tb_1\".\"from_teammate_id\"", forward_sql)
  @test occursin("\"teammate\" AS \"Tb_2\" ON \"Tb_1\".\"to_teammate_id\" = \"Tb_2\".\"id\"", forward_sql)

  # --- Reverse: the related_name accessor, which must mirror the two legs ------------------------
  reverse = M2MSELF.Teammate.objects
  reverse.filter("teammate_of__driverref" => "prost")
  reverse.values("driverref")
  reverse.distinct()
  reverse_sql = inspect_query(reverse)[:sql_text]

  @test occursin("\"teammate_teammates\" AS \"Tb_1\" ON \"Tb\".\"id\" = \"Tb_1\".\"to_teammate_id\"", reverse_sql)
  @test occursin("\"teammate\" AS \"Tb_2\" ON \"Tb_1\".\"from_teammate_id\" = \"Tb_2\".\"id\"", reverse_sql)

  # The two directions are genuinely different queries — on the bug both legs referenced one column,
  # so traversing forward and traversing back were indistinguishable.
  @test forward_sql != reverse_sql

  # --- The relation is registered on ONE model, forward and reverse both -------------------------
  fwd_rel = Models.get_many_to_many_relation(M2MSELF.Teammate, "teammates")
  rev_rel = M2MSELF.Teammate.related_objects["teammate_of"]
  @test fwd_rel.owner_column == "from_teammate_id"
  @test fwd_rel.related_column == "to_teammate_id"
  @test rev_rel isa Models.ManyToManyRelation
  @test rev_rel.reverse
  # The reverse relation swaps the two ends; the through table is the same one read backwards.
  @test rev_rel.owner_column == fwd_rel.related_column
  @test rev_rel.related_column == fwd_rel.owner_column
  @test rev_rel.through_table == fwd_rel.through_table

  # --- The non-`id` primary key fixture reaches the same place ----------------------------------
  rival_rel = Models.get_many_to_many_relation(M2MSELF.Rival, "rivals")
  @test rival_rel.owner_column == "from_rival_ref_code"
  @test rival_rel.related_column == "to_rival_ref_code"
end

# ─────────────────────────────────────────────────────────────────────────────
# ManyToManyField (#364, adjacent): an explicit `through=` on a self-relation still fails LOUDLY.
# Nothing here changed, and pinning it says so. `_infer_through_field` scans the through model for
# foreign keys to the target; on a self-relation both sides find the same TWO, so it refuses rather
# than guessing which end is which. That matches Django, which requires `through_fields` in exactly
# this case, and the message names the escape hatch.
# ─────────────────────────────────────────────────────────────────────────────
@testset "an explicit through= on a self-relation demands explicit source/target fields (#364)" begin
  settings = PormG.Configuration.Settings(connections = M2MMockPostgres(), change_data = true)

  driver = Models.Model("racer", id = Models.IDField(), surname = Models.CharField())
  rivalry = Models.Model("rivalry",
    id = Models.IDField(),
    challenger = Models.ForeignKey(driver, on_delete=Models.CASCADE),
    defender = Models.ForeignKey(driver, on_delete=Models.CASCADE),
  )

  err = @test_throws PormG.ModelDefinitionError Models._relation_from_many_to_many(
    driver, "Racer", "rivals", Models.ManyToManyField(driver, through=rivalry), driver, "Racer", settings)
  @test occursin("multiple foreign keys", err.value.msg)
  @test occursin("source_field", err.value.msg)

  # And pinning both ends resolves it. The pin names the through model's own FK FIELDS; each is then
  # resolved to its physical column (#377), which is a no-op here because neither declares a
  # `db_column` — the `db_column`-carrying case is covered by its own testset above.
  resolved = Models._relation_from_many_to_many(
    driver, "Racer", "rivals",
    Models.ManyToManyField(driver, through=rivalry, source_field="challenger", target_field="defender"),
    driver, "Racer", settings)
  @test resolved.owner_column == "challenger"
  @test resolved.related_column == "defender"
  @test resolved.through_table == "rivalry"
end

# ─────────────────────────────────────────────────────────────────────────────
# M2M target resolution: a binding that holds no model falls through to the logical name (#782)
# Inside a models module `position` is `Base.position`, so the binding lookup in
# `_resolve_model_reference` finds a FUNCTION. It used to return it unchecked and the `::PormGModel`
# return conversion escaped as a raw `MethodError` — on the strict path (`set_models`) and the lenient
# one alike, because `_try_resolve_model_reference` only swallows `ModelDefinitionError`. The planner
# already resolved this input through `_resolve_target_model`, so the two paths disagreed (#762).
# ─────────────────────────────────────────────────────────────────────────────
@testset "an M2M target named like a Base binding resolves by logical name (#782)" begin
  # Precondition: the name really is bound to something that is not a model, which is the shape.
  probe = Module(:M2MBaseNameProbe)
  @test isdefined(probe, :position)
  @test !(getfield(probe, :position) isa PormGModel)

  # The issue's own repro: a lone model whose logical name collides with `Base.position`.
  m = Module(:M2MBaseNameResolve)
  Core.eval(m, :(import PormG; import PormG.Models))
  Core.eval(m, :(Pos = Models.Model("position", id = Models.IDField())))
  Core.eval(m, :(Models.@models Pos))   # #1602: the model set
  pos = Core.eval(m, :(Pos))
  # #1601: a `to` string names a DECLARED model, so the function the binding holds is never a candidate.
  @test Models._resolve_target_model("position", m) === pos

  # The acceptance criterion: a `ManyToManyField("position")` registers through `set_models`, and the
  # relation points at the model rather than failing on the function the binding holds.
  app = Module(:M2MBaseNameApp)
  Core.eval(app, :(import PormG; import PormG.Models))
  Core.eval(app, :(Pos = Models.Model("position", id = Models.IDField(), label = Models.CharField())))
  Core.eval(app, :(Grid = Models.Model("grid_slot",
    id = Models.IDField(),
    positions = Models.ManyToManyField("position", related_name = "grid_slots"),
  )))
  Core.eval(app, :(Models.@models Pos Grid))   # #1602: the model set
  Models.set_models(app, "m2m_mock")
  grid = Core.eval(app, :(Grid))
  rel = Models.get_many_to_many_relation(grid, "positions")
  @test rel.related_model_resolved === Core.eval(app, :(Pos))
  @test rel.related_model == "position"

  # When nothing matches either, the lenient lookup answers `nothing` and the strict one raises the
  # taxonomy's `ModelDefinitionError` — never the `MethodError` a non-model binding produced.
  lone = Module(:M2MBaseNameMissing)
  Core.eval(lone, :(import PormG; import PormG.Models))
  Core.eval(lone, :(Models.@models))
  @test Models._resolve_target_model("position", lone) === nothing
  err = @test_throws PormG.ModelDefinitionError Models._declared_target(lone, "position", pos, "grids", "ManyToManyField")
  @test occursin("position", err.value.msg)
end

# ─────────────────────────────────────────────────────────────────────────────
# #1355: many-to-many writes split under the connection's bind-parameter limit
# What: the groups `remove`/`set` and SQLite's `add` bind their target ids in, on a SQLite older than
# 3.32 (999 parameters) and a MySQL driver at 4096; and that one statement runs without a transaction.
# SQL: `DELETE … WHERE owner = ? AND related IN (?, …)` per group (one parameter per id plus the
# owner's), SQLite's `WITH "v"("o", "r") AS (VALUES (?, ?), …) INSERT …` per group (two per id, #1473) — asserted live in
# test/integration/test_many_to_many.jl past each engine's real limit.
# Why: each was one statement whatever the target count, so a large remove raised on MySQL before it
# was sent and a large SQLite add failed at the driver, as the bulk writers no longer do (#84).
# ─────────────────────────────────────────────────────────────────────────────
struct M2MLimitSQLite1355 <: PormG.PormGSQLite end
PormG.backend_sqlite_version(::M2MLimitSQLite1355) = 3029000
struct M2MLimitMySQL1355 <: PormG.PormGMySQL end
PormG.backend_mysql_parameter_limit(::M2MLimitMySQL1355) = 4096

@testset "#1355: many-to-many writes split under the bind-parameter limit" begin
  QB = PormG.QueryBuilder
  ids(n) = Any[i for i in 1:n]
  sizes(conn, n, per, fixed) = length.(QB._m2m_id_chunks(conn, ids(n), per, fixed, :many_to_many_remove))
  # remove: 998 ids and the owner fill a 999-parameter statement; one more id is a second statement.
  @test sizes(M2MLimitSQLite1355(), 998, 1, 1) == [998]
  @test sizes(M2MLimitSQLite1355(), 999, 1, 1) == [998, 1]
  @test sizes(M2MLimitMySQL1355(), 4096, 1, 1) == [4095, 1]
  # SQLite's add binds two per target: 499 targets per statement.
  @test sizes(M2MLimitSQLite1355(), 1000, 2, 0) == [499, 499, 2]
  # Every id lands in exactly one group, in order.
  @test reduce(vcat, collect.(QB._m2m_id_chunks(M2MLimitSQLite1355(), ids(2500), 1, 1, :many_to_many_remove))) == ids(2500)
  # One statement runs as it did, with no transaction of its own.
  @test QB._m2m_in_one_transaction(() -> :ran, PormG.config["m2m_mock"], 1) === :ran
end

# ─────────────────────────────────────────────────────────────────────────────
# #1399 / #1413: PostgreSQL's many-to-many add is one statement, whatever the number of targets
# What: the statements an `add` sends on a recording PostgreSQL pool. Any number of targets is ONE
# `INSERT … SELECT … FROM unnest($2::bigint[])` with three parameters and no transaction of its own (one
# statement is atomic); a repeated target is bound once; inside a caller's transaction it runs on that
# connection, which the caller commits; a failure is raised and the connection goes back to the pool.
# SQL: INSERT INTO "seasons_drivers" ("seasons_id", "drivers_id") SELECT $1, "u"."x" FROM unnest($2::bigint[])
#      AS "u"("x") WHERE NOT EXISTS (SELECT 1 FROM "seasons_drivers" AS "e" WHERE "e"."seasons_id" = $3 AND
#      "e"."drivers_id" = "u"."x"); — asserted live in test/integration/test_many_to_many.jl.
# Why: #1399 put the per-target statements in one transaction, which held its locks for N round trips;
# #1413 sends one statement. One statement cannot see its own inserts, so a repeat must be dropped
# before it is built, or it links twice (no unique key) or raises (with one).
# ─────────────────────────────────────────────────────────────────────────────
mutable struct FakeConn1399
  id::Int
end
mutable struct MockPGPool1399 <: PormG.PormGPostgres
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  lock::ReentrantLock
  fail_on::Int              # the INSERT, counted from 1, that fails; 0 for none
  inserts::Int
  executed::Vector{String}  # every statement the "driver" received, in order
  bound::Vector{Vector{Any}}  # each statement's parameters, in order
  links::Vector{Any}          # the rows a SELECT answers: the ids linked now, for `set`
end
MockPGPool1399() = MockPGPool1399(Any[FakeConn1399(1)], [true], "mock://pg1399", 1, ReentrantLock(), 0, 0, String[],
                                  Vector{Any}[], Any[])
PormG.backend_is_alive(::MockPGPool1399, conn) = conn isa FakeConn1399
PormG.backend_connect(::MockPGPool1399; kwargs...) = FakeConn1399(2)
_bound1399(params) = params isa PormG.PormGPostgresParam ? collect(Any, params.parameters) :
                     params isa PormG.AbstractPormGParam ? PormG.QueryBuilder.get_final_parameters(params) :
                     params === nothing ? Any[] : collect(Any, params)
function PormG.backend_execute_async(pool::MockPGPool1399, conn, sql::String, params)
  push!(pool.executed, sql)
  push!(pool.bound, _bound1399(params))
  failing = startswith(sql, "INSERT") && (pool.inserts += 1) == pool.fail_on
  return @async begin
    failing && error("mock: foreign key violation")
    startswith(sql, "SELECT") ? pool.links : NamedTuple[]
  end
end

const POOL_1399 = MockPGPool1399()
PormG.config["m2m_tx_mock_1399"] = PormG.Configuration.Settings(
  connections = POOL_1399, change_data = true, db_def_folder = "m2m_tx_mock_1399")

module ManyToManyTx1399
import PormG
import PormG.Models
Driver = Models.Model("drivers", id = Models.IDField(), surname = Models.CharField())
Season = Models.Model("seasons", id = Models.IDField(), year = Models.IntegerField(),
  drivers = Models.ManyToManyField(Driver, related_name = "seasons"))
Models.@models Driver Season
PormG.Models.set_models(@__MODULE__, "m2m_tx_mock_1399")
end

# What: `set` over current links 1 and 2, with the targets as numbers, as text and mixed with a repeat; then a real change.
#   Then text ids read back, `"007"` and `"7"`, as from a key that is a foreign key to a text key.
# Expected SQL: the `SELECT` of the current ids and no write; for the change, one `DELETE` of 1 and one `INSERT` of 3. The
#   two text ids stay two rows: `set("007")` deletes the link to `"7"`.
# Why: `set` compared the text `"1"` with the integer 1 it read back, so it deleted both links, inserted them again
#   under new ids and returned `(added = 2, removed = 2)`.
@testset "a many-to-many set takes an integer key's text as that key" begin
  rel = Models.get_many_to_many_relation(ManyToManyTx1399.Season, "drivers")
  manager = PormG.QueryBuilder.ManyToManyManager(ManyToManyTx1399.Season, ManyToManyTx1399.Driver, rel, 1)
  writes() = [first(split(sql)) => last(b) for (sql, b) in zip(POOL_1399.executed, POOL_1399.bound)
              if startswith(sql, r"INSERT|DELETE")]
  try
    POOL_1399.inserts = POOL_1399.fail_on = 0
    append!(POOL_1399.links, [NamedTuple{(Symbol(rel.related_column),)}((id,)) for id in (1, 2)])
    for targets in ((1, 2), ("1", "2"), ("2", 1, "1"))
      empty!(POOL_1399.executed); empty!(POOL_1399.bound)
      @test PormG.QueryBuilder.set(manager, targets...) == (added = 0, removed = 0)
      @test isempty(writes())
    end
    empty!(POOL_1399.executed); empty!(POOL_1399.bound)
    @test PormG.QueryBuilder.set(manager, "2", "3") == (added = 1, removed = 1)
    @test first.(writes()) == ["DELETE", "INSERT"]
    @test 3 in only(b for (sql, b) in zip(POOL_1399.executed, POOL_1399.bound) if startswith(sql, "INSERT"))[2]
    copy!(POOL_1399.links, [NamedTuple{(Symbol(rel.related_column),)}((id,)) for id in ("007", "7")])
    empty!(POOL_1399.executed); empty!(POOL_1399.bound)
    @test PormG.QueryBuilder.set(manager, "007") == (added = 0, removed = 1)
    @test writes() == ["DELETE" => "7"]
  finally
    empty!(POOL_1399.links)
  end
end

# What: `add` and `set` with a target that has no key: `nothing`, `missing`, a vector holding one, a row without its key.
#   Then `remove` with one.
# Expected SQL: none for `add` and `set`, which raise `InvalidValueError` naming the related key; `remove` sends its DELETE,
#   which matches no row, as before.
# Why: SQLite linked the owner to NULL and `set` reported it as added, after unlinking the others; the servers failed on
#   the through table's NOT NULL.
@testset "a many-to-many target with no key is refused by add and set" begin
  rel = Models.get_many_to_many_relation(ManyToManyTx1399.Season, "drivers")
  manager = PormG.QueryBuilder.ManyToManyManager(ManyToManyTx1399.Season, ManyToManyTx1399.Driver, rel, 1)
  POOL_1399.inserts = POOL_1399.fail_on = 0
  for (name, write) in (("add", PormG.QueryBuilder.add), ("set", PormG.QueryBuilder.set)),
      targets in ((nothing,), (missing,), (1, nothing), ([1, missing],), (Dict(:id => nothing),), ((id = missing, surname = "Senna"),))
    empty!(POOL_1399.executed)
    e = try write(manager, targets...); nothing catch err; err end
    @test (name, string(targets), typeof(e)) == (name, string(targets), PormG.InvalidValueError)
    @test isempty(POOL_1399.executed)
    e isa PormG.InvalidValueError && @test e.field == "id" && occursin("many-to-many $name", PormG.error_message(e))
  end
  empty!(POOL_1399.executed); empty!(POOL_1399.bound)
  @test PormG.QueryBuilder.remove(manager, nothing) === nothing
  @test startswith(only(POOL_1399.executed), "DELETE")
  empty!(POOL_1399.executed); empty!(POOL_1399.bound)
  # No target at all is not a missing one: `set()` and `set([])` still clear.
  @test PormG.QueryBuilder.set(manager) == (added = 0, removed = 0) == PormG.QueryBuilder.set(manager, Any[])
end

module ManyToManyRelationalKey
import PormG
import PormG.Models
Code = Models.Model("codes", code = Models.CharField(primary_key = true, max_length = 8))
Car = Models.Model("cars", code = Models.OneToOneField(Code, pk_field = "code", primary_key = true))
Entry = Models.Model("entries", car = Models.OneToOneField(Car, pk_field = "code", primary_key = true))
Season = Models.Model("seasons", id = Models.IDField(), cars = Models.ManyToManyField(Car, related_name = "seasons"),
  entries = Models.ManyToManyField(Entry, related_name = "seasons"))
Models.@models Code Car Entry Season
PormG.Models.set_models(@__MODULE__, "m2m_tx_mock_1399")
end

# What: a related key that is a `OneToOneField` to a text key, one hop and two hops away, and the same key as the owner's.
# Expected SQL: `… FROM unnest($2::varchar[]) …` binding the text as given: `"007"` and `"7"` are two targets.
# Why: a relational field's own type is always BIGINT, so `"lotus"` was refused as no number and `"007"` was bound as 7.
@testset "a many-to-many key that is a relation takes the final key's type" begin
  QB = PormG.QueryBuilder
  K = ManyToManyRelationalKey
  reset!() = (empty!(POOL_1399.executed); empty!(POOL_1399.bound); POOL_1399.inserts = POOL_1399.fail_on = 0)
  for (field, related) in (("cars", K.Car), ("entries", K.Entry))
    manager = QB.ManyToManyManager(K.Season, related, Models.get_many_to_many_relation(K.Season, field), 1)
    reset!()
    QB.add(manager, "lotus", "007", "7", "lotus")
    @test occursin("FROM unnest(\$2::varchar[]) AS", only(POOL_1399.executed))
    @test only(POOL_1399.bound)[2] == Any["lotus", "007", "7"]
    reset!()
    QB.remove(manager, "007")
    @test only(POOL_1399.bound)[2] == "007"
  end
  # The owner's side, through the reverse accessor's relation.
  reverse = QB.ManyToManyManager(K.Car, K.Season, Models.get_many_to_many_relation(K.Car, "seasons"), "007")
  reset!()
  QB.add(reverse, 1)
  @test only(POOL_1399.bound)[1] == "007" && occursin("::bigint[]", only(POOL_1399.executed))
  # `set` compares with what the column returned: text ids as text; integers, from a column PormG created as BIGINT, as numbers.
  cars = Models.get_many_to_many_relation(K.Season, "cars")
  manager = QB.ManyToManyManager(K.Season, K.Car, cars, 1)
  for (ids, targets) in ((Any["007", "7"], ("7", "007")), (Any[7, 8], ("7", "8")))
    reset!()
    copy!(POOL_1399.links, [NamedTuple{(Symbol(cars.related_column),)}((id,)) for id in ids])
    try
      @test (ids, QB.set(manager, targets...)) == (ids, (added = 0, removed = 0))
    finally
      empty!(POOL_1399.links)
    end
  end
  # A NULL link, written before `add` refused one, says nothing about the key's type: the text stays text.
  reset!()
  push!(POOL_1399.links, NamedTuple{(Symbol(cars.related_column),)}((missing,)))
  try
    QB.set(manager, "007")
    @test any(b -> length(b) == 3 && b[2] == Any["007"], POOL_1399.bound)
  finally
    empty!(POOL_1399.links)
  end
  reset!()
end

@testset "#1399 / #1413: PostgreSQL's many-to-many add is one statement" begin
  rel = Models.get_many_to_many_relation(ManyToManyTx1399.Season, "drivers")
  manager = PormG.QueryBuilder.ManyToManyManager(ManyToManyTx1399.Season, ManyToManyTx1399.Driver, rel, 1)
  sent() = [first(split(sql)) for sql in POOL_1399.executed]
  function reset!(fail_on::Int = 0)
    empty!(POOL_1399.executed)
    empty!(POOL_1399.bound)
    POOL_1399.inserts = 0
    POOL_1399.fail_on = fail_on
  end
  table = PormG.QueryBuilder.safe_table_identifier(rel.through_table, POOL_1399)
  owner = PormG.QueryBuilder.safe_column_identifier(rel.owner_column, POOL_1399)
  related = PormG.QueryBuilder.safe_column_identifier(rel.related_column, POOL_1399)
  expected_sql = "INSERT INTO $table ($owner, $related) SELECT \$1, \"u\".\"x\" FROM unnest(\$2::bigint[]) AS \"u\"(\"x\") " *
                 "WHERE NOT EXISTS (SELECT 1 FROM $table AS \"e\" WHERE \"e\".$owner = \$3 AND \"e\".$related = \"u\".\"x\");"

  # One target: one statement, its id in a one-element array.
  reset!()
  @test PormG.QueryBuilder.add(manager, 7) === nothing
  @test POOL_1399.executed == [expected_sql]
  @test POOL_1399.bound == [Any[1, Any[7], 1]]

  # Several targets: still one statement, three parameters, and no transaction of its own.
  reset!()
  @test PormG.QueryBuilder.add(manager, 7, 8, 9) === nothing
  @test POOL_1399.executed == [expected_sql]
  @test POOL_1399.bound == [Any[1, Any[7, 8, 9], 1]]

  # A repeated target is bound once, first occurrence first — including an integer key given as text,
  # which the column compares as its number. Mutation gate: without the dedupe the array is
  # [7, 8, 7, "8"] and one statement inserts 7 and 8 twice.
  reset!()
  PormG.QueryBuilder.add(manager, 7, 8, 7, "8")
  @test POOL_1399.bound == [Any[1, Any[7, 8], 1]]
  # Integer text alone, or first, is bound as its integer, not as the text the formatter kept.
  reset!()
  PormG.QueryBuilder.add(manager, "8", 7)
  @test POOL_1399.bound == [Any[1, Any[8, 7], 1]] && POOL_1399.bound[1][2][1] isa Int64

  # The statement fails: the error is raised and the connection is back in the pool.
  reset!(1)
  @test_throws PormG.PormGError PormG.QueryBuilder.add(manager, 7, 8, 9)
  @test sent() == ["INSERT"]
  @test all(POOL_1399.available)

  # Inside the caller's transaction it runs on that connection; the caller commits.
  reset!()
  PormG.ConnectionPool.atomic("m2m_tx_mock_1399") do
    PormG.QueryBuilder.add(manager, 7, 8)
  end
  @test sent() == ["BEGIN;", "INSERT", "COMMIT;"]
  @test all(POOL_1399.available)
  reset!()
end

# ─────────────────────────────────────────────────────────────────────────────
# #1413: the PostgreSQL array is typed from the related key, and two spellings of one target bind once
# What: a UUID related key binds a `uuid[]` of lower-cased ids, a target given in both cases once; a
# CharField related key binds a `varchar[]` and keeps a numeric text as text: `"5"` and `"05"` are two keys.
# SQL: … FROM unnest($2::uuid[]) …, … FROM unnest($2::varchar[]) …
# Why: the array's type is what the column compares the targets with (`_pg_bulk_param_type`, as the bulk
# writers type theirs); a key typed as `bigint` regardless would fail on any other key, and the only
# live fixtures have `IDField` keys. A spelling the dedupe missed would insert one target twice.
# ─────────────────────────────────────────────────────────────────────────────
module ManyToManyKeys1413
import PormG
import PormG.Models
Livery = Models.Model("liveries", uid = Models.UUIDField(primary_key = true), name = Models.CharField())
Grid = Models.Model("grids", slot = Models.CharField(primary_key = true, max_length = 8))
Season = Models.Model("seasons", id = Models.IDField(), year = Models.IntegerField(),
  liveries = Models.ManyToManyField(Livery, related_name = "seasons"),
  grids = Models.ManyToManyField(Grid, related_name = "seasons"))
Models.@models Livery Grid Season
PormG.Models.set_models(@__MODULE__, "m2m_tx_mock_1399")
end

@testset "#1413: PostgreSQL's add types its array from the related key" begin
  QB = PormG.QueryBuilder
  manager(field, related) = QB.ManyToManyManager(ManyToManyKeys1413.Season, related,
                                                 Models.get_many_to_many_relation(ManyToManyKeys1413.Season, field), 1)
  reset!() = (empty!(POOL_1399.executed); empty!(POOL_1399.bound); POOL_1399.inserts = 0; POOL_1399.fail_on = 0)
  uid = "123e4567-e89b-12d3-a456-426614174000"
  reset!()
  QB.add(manager("liveries", ManyToManyKeys1413.Livery), uid, uppercase(uid))
  @test occursin("FROM unnest(\$2::uuid[]) AS", only(POOL_1399.executed))
  @test POOL_1399.bound == [Any[1, Any[uid], 1]]
  reset!()
  QB.add(manager("grids", ManyToManyKeys1413.Grid), "5", "05", "5")
  @test occursin("FROM unnest(\$2::varchar[]) AS", only(POOL_1399.executed))
  @test POOL_1399.bound == [Any[1, Any["5", "05"], 1]]
  reset!()
end

# ─────────────────────────────────────────────────────────────────────────────
# #1413: MySQL's many-to-many add is one statement per group of targets, split under the bind limit
# What: the statements an `add` sends on a recording MySQL pool whose driver binds 4096 parameters: up
# to 2048 targets (two parameters each) are one statement with no transaction of its own; 2049 are two
# statements, 2048 rows then 1, in one transaction; a repeated target is bound once.
# SQL: INSERT INTO `seasons_drivers` (`seasons_id`, `drivers_id`) SELECT `v`.`o`, `v`.`r` FROM
#      (VALUES ROW(?, ?), …) AS `v` (`o`, `r`) WHERE NOT EXISTS (SELECT 1 FROM `seasons_drivers` AS `e`
#      WHERE `e`.`seasons_id` = `v`.`o` AND `e`.`drivers_id` = `v`.`r`); — live past the limit in
#      test/integration/test_many_to_many.jl.
# Why: one statement per target held the add's locks, and the ranges its NOT EXISTS reads, for N round
# trips; one statement for all of them would exceed the driver's bind limit past 2048 targets.
# ─────────────────────────────────────────────────────────────────────────────
mutable struct MockMyPool1413 <: PormG.PormGMySQL
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  lock::ReentrantLock
  executed::Vector{String}
  bound::Vector{Vector{Any}}
end
MockMyPool1413() = MockMyPool1413(Any[FakeConn1399(1)], [true], "mock://my1413", 1, ReentrantLock(), String[],
                                  Vector{Any}[])
PormG.backend_is_alive(::MockMyPool1413, conn) = conn isa FakeConn1399
PormG.backend_connect(::MockMyPool1413; kwargs...) = FakeConn1399(2)
PormG.backend_mysql_parameter_limit(::MockMyPool1413) = 4096
function PormG.backend_execute_async(pool::MockMyPool1413, conn, sql::String, params)
  push!(pool.executed, sql)
  push!(pool.bound, _bound1399(params))
  return @async NamedTuple[]
end

const POOL_1413 = MockMyPool1413()
PormG.config["m2m_my_mock_1413"] = PormG.Configuration.Settings(
  connections = POOL_1413, change_data = true, db_def_folder = "m2m_my_mock_1413")

module ManyToManyMy1413
import PormG
import PormG.Models
Driver = Models.Model("drivers", id = Models.IDField(), surname = Models.CharField())
Season = Models.Model("seasons", id = Models.IDField(), year = Models.IntegerField(),
  drivers = Models.ManyToManyField(Driver, related_name = "seasons"))
Models.@models Driver Season
PormG.Models.set_models(@__MODULE__, "m2m_my_mock_1413")
end

@testset "#1413: MySQL's many-to-many add is one statement per group under the bind limit" begin
  rel = Models.get_many_to_many_relation(ManyToManyMy1413.Season, "drivers")
  manager = PormG.QueryBuilder.ManyToManyManager(ManyToManyMy1413.Season, ManyToManyMy1413.Driver, rel, 1)
  reset!() = (empty!(POOL_1413.executed); empty!(POOL_1413.bound))
  inserts() = filter(sql -> startswith(sql, "INSERT"), POOL_1413.executed)
  rows(sql) = count("ROW(?, ?)", sql)

  # Three targets: one statement, the exact shape.
  reset!()
  PormG.QueryBuilder.add(manager, 7, 8, 9)
  table = PormG.QueryBuilder.safe_table_identifier(rel.through_table, POOL_1413)
  owner = PormG.QueryBuilder.safe_column_identifier(rel.owner_column, POOL_1413)
  related = PormG.QueryBuilder.safe_column_identifier(rel.related_column, POOL_1413)
  @test POOL_1413.executed == ["INSERT INTO $table ($owner, $related) SELECT `v`.`o`, `v`.`r` " *
    "FROM (VALUES ROW(?, ?), ROW(?, ?), ROW(?, ?)) AS `v` (`o`, `r`) WHERE NOT EXISTS (SELECT 1 FROM $table " *
    "AS `e` WHERE `e`.$owner = `v`.`o` AND `e`.$related = `v`.`r`);"]
  @test POOL_1413.bound == [Any[1, 7, 1, 8, 1, 9]]

  # Integer text is bound as its integer: a `VALUES` column mixing numbers and text would be text,
  # which MySQL compares with the key as a double.
  reset!()
  PormG.QueryBuilder.add(manager, "7")
  @test POOL_1413.bound == [Any[1, 7]] && POOL_1413.bound[1][2] isa Int64

  # 2048 targets fill one statement (4096 parameters); no transaction.
  reset!()
  PormG.QueryBuilder.add(manager, collect(1:2048))
  @test length(POOL_1413.executed) == 1 && rows(only(POOL_1413.executed)) == 2048

  # 2049: two statements, 2048 rows then 1, in one transaction.
  reset!()
  PormG.QueryBuilder.add(manager, collect(1:2049))
  @test first(POOL_1413.executed) == "START TRANSACTION;" && last(POOL_1413.executed) == "COMMIT;"
  @test rows.(inserts()) == [2048, 1]
  @test POOL_1413.bound[end - 1] == Any[1, 2049]

  # 2049 targets of which one is a repeat: 2048 distinct, one statement.
  reset!()
  PormG.QueryBuilder.add(manager, vcat(collect(1:2048), [5]))
  @test length(POOL_1413.executed) == 1 && rows(only(POOL_1413.executed)) == 2048
  reset!()
end

# ─────────────────────────────────────────────────────────────────────────────
# #1473: SQLite's many-to-many add skips a linked pair with NOT EXISTS, and drops a repeat first
# What: the statements an `add` sends on a recording SQLite pool on a SQLite older than 3.32 (999
# parameters, 499 targets a statement): three targets are one statement with no transaction of its own;
# a target given twice, or once as a number and once as integer text, is bound once; 500 distinct targets
# are two statements, 499 rows then 1, in one transaction; 500 targets with one repeat are one statement.
# SQL: WITH "v"("o", "r") AS (VALUES (?, ?), …) INSERT INTO "seasons_drivers" ("seasons_id", "drivers_id")
#      SELECT "v"."o", "v"."r" FROM "v" WHERE NOT EXISTS (SELECT 1 FROM "seasons_drivers" AS "e" WHERE
#      "e"."seasons_id" = "v"."o" AND "e"."drivers_id" = "v"."r"); — live in
#      test/integration/test_many_to_many.jl, on an explicit through model without a unique key.
# Why: the add was `INSERT OR IGNORE … VALUES`, which skips a pair only on the through table's unique
# key: an explicit through model without one got a second row for a target linked already or given
# twice, where PostgreSQL and MySQL link it once.
# ─────────────────────────────────────────────────────────────────────────────
mutable struct MockSLPool1473 <: PormG.PormGSQLite
  connections::Vector{Any}
  available::Vector{Bool}
  connection_string::String
  pool_size::Int
  split_read_write::Bool
  writer_slot::Int
  reader_cursor::Int
  lock::ReentrantLock
  write_lock::ReentrantLock
  executed::Vector{String}
  bound::Vector{Vector{Any}}
end
MockSLPool1473() = MockSLPool1473(Any[FakeConn1399(1)], [true], "mock://sl1473", 1, false, 1, 0,
                                  ReentrantLock(), ReentrantLock(), String[], Vector{Any}[])
PormG.backend_is_alive(::MockSLPool1473, conn) = conn isa FakeConn1399
PormG.backend_connect(::MockSLPool1473; kwargs...) = FakeConn1399(2)
PormG.backend_sqlite_version(::MockSLPool1473) = 3029000
function PormG.backend_execute(pool::MockSLPool1473, conn, sql::String, params)
  push!(pool.executed, sql)
  push!(pool.bound, _bound1399(params))
  return NamedTuple[]
end

const POOL_1473 = MockSLPool1473()
PormG.config["m2m_sl_mock_1473"] = PormG.Configuration.Settings(
  connections = POOL_1473, change_data = true, db_def_folder = "m2m_sl_mock_1473")

module ManyToManySL1473
import PormG
import PormG.Models
Driver = Models.Model("drivers", id = Models.IDField(), surname = Models.CharField())
Season = Models.Model("seasons", id = Models.IDField(), year = Models.IntegerField(),
  drivers = Models.ManyToManyField(Driver, related_name = "seasons"))
Models.@models Driver Season
PormG.Models.set_models(@__MODULE__, "m2m_sl_mock_1473")
end

@testset "#1473: SQLite's many-to-many add skips a linked pair and binds a repeat once" begin
  rel = Models.get_many_to_many_relation(ManyToManySL1473.Season, "drivers")
  manager = PormG.QueryBuilder.ManyToManyManager(ManyToManySL1473.Season, ManyToManySL1473.Driver, rel, 1)
  reset!() = (empty!(POOL_1473.executed); empty!(POOL_1473.bound))
  inserts() = filter(sql -> startswith(sql, "WITH"), POOL_1473.executed)
  rows(sql) = count("(?, ?)", sql)

  # Three targets: one statement, the exact shape.
  reset!()
  PormG.QueryBuilder.add(manager, 7, 8, 9)
  table = PormG.QueryBuilder.safe_table_identifier(rel.through_table, POOL_1473)
  owner = PormG.QueryBuilder.safe_column_identifier(rel.owner_column, POOL_1473)
  related = PormG.QueryBuilder.safe_column_identifier(rel.related_column, POOL_1473)
  @test POOL_1473.executed == ["WITH \"v\"(\"o\", \"r\") AS (VALUES (?, ?), (?, ?), (?, ?)) " *
    "INSERT INTO $table ($owner, $related) SELECT \"v\".\"o\", \"v\".\"r\" FROM \"v\" WHERE NOT EXISTS " *
    "(SELECT 1 FROM $table AS \"e\" WHERE \"e\".$owner = \"v\".\"o\" AND \"e\".$related = \"v\".\"r\");"]
  @test POOL_1473.bound == [Any[1, 7, 1, 8, 1, 9]]

  # A repeat, and an integer key's integer text, are one target: one statement does not see its own
  # inserts, so each would pass NOT EXISTS again.
  reset!()
  PormG.QueryBuilder.add(manager, 7, 8, 7, "8")
  @test POOL_1473.bound == [Any[1, 7, 1, 8]] && POOL_1473.bound[1][4] isa Int64

  # 499 targets fill one statement (998 parameters); no transaction.
  reset!()
  PormG.QueryBuilder.add(manager, collect(1:499))
  @test length(POOL_1473.executed) == 1 && rows(only(POOL_1473.executed)) == 499

  # 500: two statements, 499 rows then 1, in one transaction.
  reset!()
  PormG.QueryBuilder.add(manager, collect(1:500))
  @test startswith(first(POOL_1473.executed), "BEGIN") && last(POOL_1473.executed) == "COMMIT;"
  @test rows.(inserts()) == [499, 1]
  @test POOL_1473.bound[end - 1] == Any[1, 500]

  # 500 targets of which one is a repeat: 499 distinct, one statement.
  reset!()
  PormG.QueryBuilder.add(manager, vcat(collect(1:499), [5]))
  @test length(POOL_1473.executed) == 1 && rows(only(POOL_1473.executed)) == 499
  reset!()
end

# ─────────────────────────────────────────────────────────────────────────────
# A ManyToManyField named by its target's table name resolves at registration and joins (#1601)
# What it tests: `ManyToManyField("m2mt_circuit")` (the target's TABLE name, not its binding) resolves
#   against the declared set at `set_models`, is written back onto the field as the model, and a
#   projection through it renders a join to "m2mt_circuit" — no name is looked up at query time. No
#   SQL is run (an offline key).
# Why it matters: the target used to stay a string, which the join path looked up as a binding.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a ManyToManyField named by table resolves at registration and joins (#1601)" begin
  key = "m2mt_offline"
  PormG.Configuration.register_offline(key)
  try
    mod = Module(:M2MTableNameTarget)
    Core.eval(mod, :(import PormG; import PormG.Models))
    Core.eval(mod, :(Circuit = Models.Model("m2mt_circuit", circuitid = Models.IDField(), name = Models.CharField())))
    Core.eval(mod, :(Driver = Models.Model("m2mt_driver", driverid = Models.IDField(),
      circuits = Models.ManyToManyField("m2mt_circuit", related_name = "drivers"))))
    Core.eval(mod, :(Models.@models Circuit Driver))
    Base.invokelatest(Models.set_models, mod, key)
    driver = Base.invokelatest(getglobal, mod, :Driver)
    circuit = Base.invokelatest(getglobal, mod, :Circuit)
    @test driver.fields["circuits"].to === circuit
    sql = PormG.inspect_query(driver.objects.values("driverid", "circuits__name"))[:sql_text]
    @test occursin("\"m2mt_circuit\"", sql)
  finally
    PormG.Configuration.unregister_connection(key)
  end
end
