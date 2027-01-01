# Server & App Patterns

When building a server (e.g., with **Nitro.jl** or **Genie.jl**), you need robust ways to initialize databases and check their health.

## Using `load_many` for Multi-DB Servers

If your server is a script and talks to multiple static databases, load them all at once, from the project root
rather than from whatever the working directory happens to be. A server that is a package binds its models at run time
instead: see [Several databases in a package](#Several-databases-in-a-package) below.

```julia
const APP_ROOT = @__DIR__   # this server script sits at the project root

db_dirs = ["db", "db_analytics", "db_tenants"]
PormG.Configuration.load_many(db_dirs; root = APP_ROOT, env = "prod")

# Then import models for each
PormG.@import_models "db/models.jl" app_models
PormG.@import_models "db_analytics/models.jl" ana_models

import .app_models as M
import .ana_models as AM
```

`root` keeps the keys short (`"db"`, `"db_analytics"`, …) while the folders resolve under
`APP_ROOT`, so the same call works at precompile time, in `__init__` and at boot without a
`cd(APP_ROOT) do … end` around it. See
[Loading from a project root](setup.md#Loading-from-a-project-root).

### Several databases in a package

`@import_models` needs a loaded configuration. In a package's module body it therefore reads every `connection.yml`,
passwords included, while the package precompiles, and the application loads the same folders again when it starts.
`include` the model files in the module body instead, and load and bind at run time. The package then precompiles on a
machine that has no `connection.yml`:

```julia
module RaceControl
using PormG, LibPQ

const APP_ROOT = normpath(joinpath(@__DIR__, ".."))

# Definitions only: no connection.yml is read. Each models file is a `module models`, so each goes in a module of its own.
module MainDB
include("../db/models.jl")
end
module LegacyDB
include("../db_legacy/models.jl")
end
import .MainDB.models as M
import .LegacyDB.models as L

# At run time, from the application's `main`.
function connect_databases(env; root = APP_ROOT)
    for (key, models, hook) in (("db", M, nothing), ("db_legacy", L, open_tunnel))
        PormG.Configuration.load(key; root, env, before_connect = hook)
        PormG.Models.set_models(models, joinpath(root, key); source = joinpath(root, key, "models.jl"))
    end
end

open_tunnel(key, settings) = ensure_vpn_connection()   # yours; returns `true` to go on
end
```

- **Two `include`s in the same module would not do.** The second `module models` replaces the first, and its models with it.
- **`before_connect`** gives one key its own hook, here the tunnel only the legacy database needs. See
  [Pre-connect hooks](connection_yml.md#Pre-connect-hooks).
- **A query before `connect_databases`** raises `InvalidConfigurationError`. Nothing is guessed.
- **Calling it from `__init__`** binds as soon as the package loads, as
  [the run-time bind](../models.md#The-run-time-bind-in-a-package) for one database does. Call it from `main` when the
  environment is known only then.

---

## Health & Connectivity Checks

PormG provides high-level functions for monitoring connection status without leaking implementation details.

- **Check if Registered:** `PormG.Configuration.is_loaded("db")::Bool`
- **Check if Reachable:** `PormG.Configuration.ping("db")::Bool` (returns `Bool`)
- **Detailed Status:** `PormG.Configuration.status("db")::NamedTuple`

Example health check for a Nitro.jl handler:

```julia
function health_check()
    db_status = PormG.Configuration.status("db")
    if db_status.reachable
        return (status="ok", db=db_status.app_env)
    else
        return (status="error", message="Database unreachable")
    end
end
```

`status()` returns a named tuple that distinguishes between three cases:
- **Not loaded:** `loaded = false`, `reachable = false`
- **Loaded but unreachable:** `loaded = true`, `reachable = false`
- **Loaded and reachable:** `loaded = true`, `reachable = true`

---

## Recommended Server Pattern

Target ergonomics for a server app:

```julia
db_dirs = [relpath(dirname(settings["source_path"]), APP_ROOT) for settings in values(config.db)]
db_keys = PormG.Configuration.load_many(db_dirs; root = APP_ROOT, env = config.env)

db_ok = all(PormG.Configuration.ping, db_keys)   # the keys load_many registered, not the paths
db_status = db_ok ? "connected" : "unavailable"
```

This is better DX than calling `get_settings(dirname(...))` from the app because it makes the contract explicit:
- `load_many(...)` is for bootstrapping.
- `is_loaded(...)` is for registration checks.
- `ping(...)` or `status(...)` is for health checks.
