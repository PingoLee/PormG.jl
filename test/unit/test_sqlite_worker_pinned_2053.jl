"""
A Julia function registered on SQLite may yield without freezing the process (#2053).

SQLite calls such a function while it holds the connection's mutex, which belongs to the operating-system thread that
locked it. With more than one Julia thread, a function that yielded let the worker's task resume on another thread. The
mutex then stayed locked, and the process stopped for good: no task ran again and SIGTERM did not end it. The worker
now stays on its thread while a statement runs.

Each case runs in a child process with 4 threads, killed after a time limit, because a freeze takes the whole process.
Before the fix `sleep` and a process froze every run made, a contended lock too, and `println` or a log line most of them.
"""

using Test
using PormG
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

const _PIN_CHILD = raw"""
using PormG, SQLite
const CP = PormG.ConnectionPool
const L = ReentrantLock()
const KIND = ARGS[1]
const WORKER = Ref{Task}()
const PINNED = Threads.Atomic{Bool}(true)   # during every call
g = KIND == "plain" ? (x -> x) :
    KIND == "sleep" ? (x -> (sleep(0.002); x)) :
    KIND == "println" ? (x -> (println(stderr, x); x)) :
    KIND == "log" ? (x -> (@info "grid" x; x)) :
    KIND == "process" ? (x -> (read(Sys.iswindows() ? `cmd /c exit 0` : `true`); x)) :
    (x -> lock(() -> (sum(rand(2000)); x), L))
f(x) = (WORKER[] = current_task(); WORKER[].sticky || (PINNED[] = false); g(x))
pool = CP.SQLiteConnectionPool(joinpath(mktempdir(), "f1.sqlite"); pool_size = 1)
conns = [CP.acquire_connection(pool) for _ in 1:8]
foreach(c -> SQLite.register(c, f; name = "grid_fn"), conns)
foreach(c -> CP.release_connection(pool, c), conns)
stop = Ref(false)
KIND == "lock" && for _ in 1:3
  Threads.@spawn while !stop[]; lock(() -> sum(rand(20000)), L); yield(); end
end
answered = Threads.Atomic{Int}(0)
@sync for _ in 1:8
  Threads.@spawn for _ in 1:20
    first(CP.fetch(pool, "SELECT grid_fn(3) AS g")).g == 3 && Threads.atomic_add!(answered, 1)
  end
end
stop[] = true
println("ANSWERED ", answered[], " THREADS ", Threads.nthreads(), " PINNED ", PINNED[], " THEN ", WORKER[].sticky)
"""

# The child's stderr is a pipe, as a service's is: `println` and a log line froze there, not on a file.
function _pin_child(kind::String; limit::Real)
  out, err = Pipe(), Pipe()
  script = tempname() * ".jl"
  write(script, _PIN_CHILD)
  cmd = `$(Base.julia_cmd()) --startup-file=no -t 4 --project=$(Base.active_project()) $script $kind`
  proc = run(pipeline(cmd; stdout = out, stderr = err); wait = false)
  close(out.in); close(err.in)
  text, noise = Threads.@spawn(read(out, String)), Threads.@spawn(read(err, String))
  killed = Timer(_ -> process_running(proc) && kill(proc, Base.SIGKILL), limit)   # a frozen process ignores SIGTERM
  wait(proc)
  close(killed)
  child = (killed = proc.termsignal == Base.SIGKILL, text = fetch(text), noise = fetch(noise))
  # What the child said, when it did not answer: a freeze prints nothing, an error its message.
  occursin("ANSWERED", child.text) || println("child $kind, killed = $(child.killed):\n", child.text, last(child.noise, 3000))
  return child
end

@testset "a registered SQL function may yield on four threads (#2053)" begin
  # ─────────────────────────────────────────────────────────────────────────
  # 160 calls from 8 tasks, for each way a function yields
  # Expected: every call answers. Before the fix the child never printed its line and was killed. `plain` does not
  # yield and answered before too: if it is killed, the machine was slow and the others say nothing.
  # The worker is pinned during each call and free after the last: pinned for good, it would wait for whatever
  # computation took its thread, however many others were idle.
  # ─────────────────────────────────────────────────────────────────────────
  # One child at a time. Started together on a Windows runner (4 cores), the six took 336 s in `using PormG, SQLite`
  # alone, and every one met its limit before its first call; one at a time each takes 8 s.
  @testset "$kind" for kind in ("plain", "sleep", "process", "lock", "println", "log")
    child = _pin_child(kind; limit = 150)
    @test !child.killed
    @test occursin("ANSWERED 160 THREADS 4 PINNED true THEN false", child.text)
  end
end
