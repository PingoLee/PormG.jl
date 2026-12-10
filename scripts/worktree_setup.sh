#!/usr/bin/env bash
# Provision a fresh PormG worktree with the untracked local state it needs to run tests: the
# gitignored integration fixtures (connection.yml, db_sl/migrations/, the integration env's
# Manifest, and optionally f1.sqlite), then instantiate both test environments. Safe to
# re-run. The ROOT Manifest.toml is deliberately not copied — see step 1 (#624). The copied
# integration Manifest is resolved again for this worktree's commit when it does not match
# (a main checkout on another commit) — see step 5.
#
# If the repo has a `.worktreeinclude`, EnterWorktree already copies the small gitignored
# files at creation time — then this script is only needed for `Pkg.instantiate()` and the
# guarded `f1.sqlite` copy. It also works standalone (re-copies everything) if you created
# the worktree with plain `git worktree add`, which does NOT process `.worktreeinclude`.
#
# Usage:
#   bash scripts/worktree_setup.sh [<worktree-path>]     # defaults to $(pwd)
#
# The f1.sqlite copy is GUARDED: if the main checkout's fixture looks like it is being
# written right now (recent mtime, or a non-empty -wal from a parallel session's suite), it
# is skipped with a warning so you never copy a torn WAL — copy it by hand once idle.

set -Eeuo pipefail

# A failing command must not end the script in silence. `set -e` exits without a word, and
# inside a command substitution it does not even name the command. This trap names the step,
# the line and the command. (A signal that kills the script itself — SIGKILL, or SIGPIPE on its
# own stdout under `| head` — is beyond any trap.) `-E` carries it into functions and substitutions; it prints only
# from the top-level shell, so a failure inside `$(…)` is reported once, by the line that
# assigns it.
STEP="start"
on_error() {  # $1 = exit status, $2 = line; both read in the trap itself, where they are current
  local rc="$1" line="$2"
  if (( BASH_SUBSHELL == 0 )); then
    echo "!! worktree_setup.sh failed in step \"$STEP\" (line $line: $BASH_COMMAND; exit $rc)" >&2
    if (( rc == 141 )); then
      echo "   exit 141 is SIGPIPE: a command wrote to a pipe whose reader had exited" >&2
    fi
  fi
  exit "$rc"
}
trap 'on_error $? $LINENO' ERR

STEP="resolve the worktree path"
WT="${1:-$(pwd)}"
WT="$(cd "$WT" && pwd)"

# The main working tree is the first entry of `git worktree list`. The awk reads the whole list
# and prints at the end. An awk that `exit`s on the first match stops reading; once the list is
# longer than git's first 4 KiB write (about 33 worktrees), git can write after awk has gone and
# die of SIGPIPE, and the longer the list the likelier it gets (always, past the 64 KiB pipe
# buffer). `pipefail` made 141 the pipeline's status and `set -e` ended the script with no output.
# `substr` keeps a path that contains spaces, which `$2` cut short.
STEP="resolve the main checkout"
MAIN="$(git -C "$WT" worktree list --porcelain |
        awk '/^worktree / && !found { main = substr($0, 10); found = 1 } END { print main }')"
if [[ -z "${MAIN:-}" || "$MAIN" == "$WT" ]]; then
  echo "!! could not resolve the main checkout for worktree: $WT" >&2
  echo "   (are you inside a worktree created from the main repo?)" >&2
  exit 1
fi
echo "main checkout : $MAIN"
echo "worktree      : $WT"

copy() {  # copy SRC -> DST if SRC exists; create parent dirs
  local src="$1" dst="$2"
  if [[ -e "$src" ]]; then
    mkdir -p "$(dirname "$dst")"
    cp -r "$src" "$dst"
    echo "  + ${src#$MAIN/}"
  fi
}

STEP="copy the gitignored fixtures"
echo "provisioning gitignored local state (idempotent; .worktreeinclude may have done these):"
# 1) The root Manifest.toml is DELIBERATELY NOT COPIED (#624).
#    It used to be, with the rationale "without this, Pkg.instantiate drops the LibPQ/SQLite
#    weakdeps that test/load_drivers.jl loads by UUID". That was true only because the main
#    checkout's manifest predates #34 and still lists the drivers as hard `[deps]` — and
#    `Pkg.instantiate()` merely WARNS about a stale manifest instead of re-resolving it. So
#    the copy propagated one un-regenerable artifact into every worktree and made the
#    package-env spelling look green in all of them, right up until any re-resolve deleted
#    both entries. Copying it now would keep rewarding the one spelling
#    `test/unit/test_documented_commands.jl` exists to forbid. Instantiate re-resolves in
#    seconds against the already-populated depot, and it resolves the truth.
# 2) Always-safe, tiny fixtures. (db_2/migrations is TRACKED — already present, not copied.)
for f in test/integration/db_sl/connection.yml \
         test/integration/db_2/connection.yml \
         test/integration/db_my/connection.yml \
         test/integration/Manifest.toml \
         test/integration/db_sl/migrations; do
  copy "$MAIN/$f" "$WT/$f"
done

# 3) f1.sqlite — guarded. Skip if the source was written in the last 30s (likely an active
#    parallel run), or if a non-empty -wal is present (an unpumped in-progress transaction).
STEP="copy f1.sqlite"
sl="$MAIN/test/integration/db_sl/f1.sqlite"
if [[ -f "$sl" ]]; then
  now=$(date +%s); busy=0
  for s in "$sl" "$sl-wal" "$sl-shm"; do
    [[ -e "$s" ]] || continue
    (( now - $(stat -c %Y "$s") < 30 )) && busy=1
  done
  [[ -s "$sl-wal" ]] && busy=1
  if (( busy )); then
    echo "  ! f1.sqlite looks busy (recent write / non-empty -wal) — SKIPPED."
    echo "    copy it manually once the other integration run is idle:"
    echo "      cp '$sl'* '$WT/test/integration/db_sl/'"
  else
    for s in "$sl" "$sl-wal" "$sl-shm"; do
      [[ -e "$s" ]] && copy "$s" "$WT/test/integration/db_sl/$(basename "$s")"
    done
  fi
fi

# 4) Maintainer-local agent material — optional. The agent rulesets and skills are not in this
#    repository; a private checkout provides `link.sh`, which links them into a checkout as
#    gitignored symlinks under .claude/ and writes CLAUDE.local.md. Absent in a contributor's
#    clone, and nothing here depends on it.
STEP="link the agent material"
linker="${PORMG_AGENT_CONFIG:-$HOME/app/agent-config}/pormg/link.sh"
if [[ -x "$linker" ]]; then
  "$linker" "$WT" || echo "  ! $linker failed — agent skills not linked (see its message above)"
fi

# 5) Instantiate BOTH test environments (#624).
#      --project=.                loads PormG itself. It carries NO SQL driver — they are
#                                 weakdeps — so it can run `Pkg.test()` but not a test script.
#      --project=test/integration carries LibPQ + SQLite + PormG (via [sources]). This is the
#                                 project for running ONE test file, unit or integration.
STEP="instantiate the package environment"
echo "instantiating (julia --project=.) ..."
julia --project="$WT" -e 'import Pkg; Pkg.instantiate()'
STEP="instantiate the integration environment"
echo "instantiating (julia --project=test/integration) ..."
# The Manifest copied in step 2 was resolved for the MAIN checkout's test/integration/Project.toml.
# When the main checkout is behind (or ahead of) this worktree's commit, the two differ, and
# `Pkg.instantiate()` refuses ("X is a direct dependency, but does not appear in the manifest") or
# installs what the other commit asked for. The copy is kept because it pins the versions main
# runs with, but it is not trusted: when `Pkg.is_manifest_current` says it was not resolved for
# this Project (false, or nothing for a Manifest with no project hash), or when instantiating it
# fails, the env is resolved for THIS worktree's Project — `Pkg.resolve()` keeps every version
# the copy pins that still fits — and instantiated again. Each fallback says so, loudly.
#
# Not fatal: this env is the heavier one (LibPQ needs a working system libpq) and `set -e`
# would abort provisioning after the copies but before the cleanup and the guidance below,
# for a failure that leaves the package env, the fixtures and f1.sqlite perfectly usable.
julia --project="$WT/test/integration" -e '
  import Pkg
  project = dirname(Base.active_project())
  current = isfile(joinpath(project, "Manifest.toml")) ? Pkg.is_manifest_current(project) : false
  if current !== true
    println(stderr, "  ! the test/integration Manifest was not resolved for this worktree'"'"'s Project.toml")
    println(stderr, "    (copied from a main checkout on another commit?) — resolving it for this commit")
    Pkg.resolve()
  end
  try
    Pkg.instantiate()
  catch err
    err isa Pkg.Types.PkgError || rethrow()
    println(stderr, "  ! instantiating the test/integration Manifest failed: ", sprint(showerror, err))
    println(stderr, "    resolving it for this worktree'"'"'s Project.toml and instantiating again")
    Pkg.resolve()
    Pkg.instantiate()
  end' || {
  echo "  ! test/integration instantiate FAILED — single-file test runs will not work until"
  echo "    you fix it: julia --project=test/integration -e 'using Pkg; Pkg.resolve(); Pkg.instantiate()'"
}
# Instantiating rewrites test/integration/Project.toml with the platform's line endings and
# nothing else, which then shows up as a hunk-less "modified" for the rest of the session.
# Drop that no-op diff — but ONLY if it really is one. This script is documented as safe to
# re-run, so an unconditional `checkout --` would silently eat a real edit on a re-run.
# `--ignore-all-space` exits 0 when the only differences are whitespace/line endings.
STEP="drop the line-ending-only Project.toml diff"
if ! git -C "$WT" diff --quiet -- test/integration/Project.toml 2>/dev/null; then
  if git -C "$WT" diff --quiet --ignore-all-space --ignore-cr-at-eol -- test/integration/Project.toml; then
    git -C "$WT" checkout -- test/integration/Project.toml
  else
    echo "  ! test/integration/Project.toml has REAL changes — left alone (not just line endings)."
  fi
fi

echo "done — worktree ready for unit + SQLite(db_sl) tests:"
echo "  full unit suite   julia -O0 --project=. -e 'using Pkg; Pkg.test()'"
echo "  one test file     julia --project=test/integration test/unit/test_<name>.jl"
echo "  (docs only)       julia --project=docs -e 'import Pkg; Pkg.develop(path=pwd()); Pkg.instantiate()'"
echo
echo "PostgreSQL (db_2) is a SHARED live database — the copied connection.yml points every worktree"
echo "at the same pormg_teste. You do not have to coordinate that by hand: the suite takes an"
echo "advisory lock on it, so a run started here QUEUES behind another session instead of"
echo "corrupting it (PORMG_TEST_LOCK_WAIT bounds the wait, default 900s). SQLite needs nothing —"
echo "f1.sqlite is copied per worktree above. MySQL (db_my, #1130) is shared like db_2 and queues"
echo "on its own GET_LOCK suite lock."

