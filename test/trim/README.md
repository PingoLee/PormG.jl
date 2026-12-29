# The `juliac --trim` fixture app

A minimal F1 application built with `juliac --trim`, the measuring stick for #1599 (a PormG app
built as a trimmed binary). It is #1616's first checkbox.

What it does (`main.jl`): boot with the connection built in code (`register_connection` and
`Models.set_models(models; key)`, #1606 — no `connection.yml` is read at run time), two creates PormG refuses
before any SQL (a date string that is not a calendar date, and a `Bool` for a text column; each prints
the refusal's type and message), the read steps of `tools/reads.jl` (a comparison filter on a date and on an
integer, `date__@gte` and `round__@lt`, an `order_by` each way, and the other common lookups: `__@gt`, `__@lte`,
`__@range`, `__@in` over integers and over text, `__@isnull` each way, `__@icontains` and `__@contains`, and the
comparisons against an expression: an `F` with arithmetic on each side, `Extract`, the `@year` transform and a
`Case`/`When` on each side, over the two races `prep.jl` seeds; #1599 layer 5, then the untyped read: `first()` and
`list()` with no type and a `values(...)` projection, each line naming every cell's type; #1599 layer 6, then the function shapes: a number function in a projection and
in a filter, `Count`/`Sum` grouped by a column, `Upper(Lower(...))` and a `Case` whose `then` is an `F`, each read into
a typed row; #1599 layer 5, then the subqueries: `__@in` a queryset, an `Exists` and a `NotExists` correlated with `OuterRef`, a correlated
`Subquery` as a column and a `Subquery` on the right of a filter, uncorrelated and correlated, each read into a typed
row; #1599 layer 5), one `Race.objects.create` that leaves the three auto-filled fields
(`created_at`, `updated_on`, `token`) to the write's default fill, and one
`Race.objects.filter("circuitid__country" => "Monaco").list(RaceRow)`, where `RaceRow` is the struct
`list(show_query = :struct)` writes (#1632), then two filters on the filled `created_at` with timestamp texts in
Django's spellings and two the grammar refuses, a truncated text and an impossible day (#1927), then an `update` of the row it wrote and a `delete` of it,
each checked by a typed read after it, then a `bulk_insert` of two races from a `Vector` of
`NamedTuple`s, read back typed, and last a `bulk_insert` whose second row validation refuses (a date that is
not a calendar date), which prints the refusal's type and message and checks that no row was written, then a
`bulk_update` of two bulk-inserted races matched on `raceid` and an `update_or_create` that inserts one explicit id
and then updates it, each read back typed and undone (#1694), and a `get_or_create` that inserts one explicit id
and then finds it through the untyped `first()` (#1599 layer 6), then deletes it, then a create through a `.copy()` of
a handler `create` wrote through (#1684), read back and undone, and last a cascading delete: a
race of its own with two pit stops (`CASCADE`) and a driver who debuted in it (`SET_NULL`), deleted and checked by
typed reads, with the pit stop and driver `prep.jl` seeds on the Monaco race left as they were (#1694, #1599 layer
7). Each step prints one line. The read-only entry, `read.jl`, runs
the same boot, read and read steps without the writes; the steps both entries share are in `steps.jl`, and the
ones the server variants share too are in `tools/reads.jl` and `tools/writes.jl`.

Not a test the unit suite runs: it needs Julia 1.13 and JuliaC. The full entry's binary completes
(#1694): it prints both refusals, fills the three automatic values, runs its `INSERT` and reads the row
back on the SQLite worker, and its typed read then returns both rows, the one it wrote included; its
`update` sets that row's `round` and its `delete` removes it, each shown by the read after it; its
`bulk_insert` writes two rows, the three auto-filled fields included, and the typed read sees both; its
`bulk_update` sets both rows' `round` and its `update_or_create` reports an insert and then an update. It
prints the JIT control's lines and exits 0. The read-only entry's binary returns its row (#1788), and the
rows its comparison filters, its `order_by`, its other lookups and its expression comparisons pick out, in order. The
`Trim (juliac)` workflow checks that both binaries still do (see "The read-only entry and its CI job"
and "The full entry's CI job" below).

## Drivers

The fixture runs on SQLite; a MySQL variant is in `mysql/` and a PostgreSQL one in `postgres/` (see
their sections below). For PostgreSQL in a `juliac --trim` build, use Postgres.jl
(`register_connection(…; adapter = "PostgreSQL", postgres_driver = "Postgres")`), as `postgres/`
does. A binary built with LibPQ 1.18
aborts before `main` with `InitError(:Infinity, MethodError(!, (false,)))`: the `__init__` of
Infinity.jl, a LibPQ dependency, calls Requires' `@require`, which makes a dynamic call the trimmed
image has no compiled code for. The cause is upstream, not in PormG. Memento, LibPQ's logging
dependency, calls `@require` in its `__init__` as well, so it would likely abort next (read from its
source, not observed, since Infinity aborts first). Until LibPQ's dependency chain stops using
Requires, a PostgreSQL variant of the fixture uses Postgres.jl. Measurements are in
[#1614](https://github.com/PingoLee/PormG.jl/issues/1614).

## Build and run

Julia 1.13.4 and JuliaC 0.3.12 (`pkg> app add JuliaC`, which installs `~/.julia/bin/juliac`). From
the repository root:

```
julia --project=test/trim -e 'using Pkg; Pkg.instantiate()'
julia --project=test/trim test/trim/prep.jl run          # seeds run/f1.sqlite under the JIT
julia --project=test/trim test/trim/main.jl run          # the JIT control: refusals, read steps, write, read, update, delete, bulk

mkdir -p build && cd build
JULIA_CPU_TARGET=native juliac --project ../test/trim --output-exe main \
  --trim=unsafe-warn --experimental ../test/trim/main.jl 2>&1 | tee build.log
cd .. && julia --project=test/trim test/trim/prep.jl run && build/main run
```

`--output-exe` takes a bare name, not a path. Pipe the build through `tee`: a redirect to a file lost
the end of the verifier report, which a spinner line overwrote (#1599 round 1). Under
`--trim=unsafe-warn` the verifier lists every dynamic call it cannot resolve ("Error #N"), and the
binary still links; a call with no compiled target then raises a catchable `MethodError` at run
time, which `main` prints with the function it missed.

**LazyJLLWrappers is held at 1.2.7** in the three fixture projects (#2060): a binary built with 1.2.8 stops at start while
it loads `Libiconv_jll`, in JuliaC's code, which does not accept an artifact directory in a library path. When `TRIM_JULIAC`
is a JuliaC release with JuliaLang/JuliaC.jl#231 and the jobs pass without the cap, remove the dependency and its `[compat]`
line in each project, and the note in `docs/src/static_compilation.md` (*Versions*).

**Roots.** Every entry calls `PormG.trim_entrypoints(<its pool type>)` at its top level, the one public
call a trimmed app makes (`docs/src/static_compilation.md`, "A trimmed application"): the query render's
run-time re-entries (`QueryBuilder._trim_render_roots`), the driver's own roots (the Postgres.jl
extension's SCRAM methods) and the LazyJLLWrappers roots Libiconv_jll needs at start. Nothing else in the
fixture roots by hand; `test/unit/test_trim_shape_pins.jl` fails on an entry that does.

## The read-only entry and its CI job

`read.jl` is `main.jl` without the write: boot, the typed read, then the read steps. Since #1788 its trimmed
binary prints the row its JIT control prints, and since #1599's layer-5 slices the rows of its comparison filters,
its `order_by`, its other lookups and its expression comparisons; it exits 0:

```
step	main	entered
step	ext	true
step	boot	ok
step	query	1 rows
step	row	1 2008 Monaco Grand Prix 2008-05-25
step	compare	date__@gte 1 rows: Brazilian Grand Prix
step	compare	round__@lt 1 rows: Monaco Grand Prix
step	order	date: Monaco Grand Prix, Brazilian Grand Prix
step	order	-date: Brazilian Grand Prix, Monaco Grand Prix
step	lookup	round__@gt 1 rows: Brazilian Grand Prix
step	lookup	round__@lte 1 rows: Monaco Grand Prix
step	lookup	date__@range 1 rows: Monaco Grand Prix
step	lookup	round__@in 1 rows: Monaco Grand Prix
step	lookup	name__@in 1 rows: Brazilian Grand Prix
step	lookup	date__@isnull false 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	lookup	date__@isnull true 0 rows: none
step	lookup	name__@icontains 1 rows: Brazilian Grand Prix
step	lookup	name__@contains 1 rows: Monaco Grand Prix
step	expr	year__@gt F(round) + 2000 1 rows: Monaco Grand Prix
step	expr	F(round) + 1 == 19 1 rows: Brazilian Grand Prix
step	expr	Extract(date, month) == 11 1 rows: Brazilian Grand Prix
step	expr	date__@year 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	expr	round__@gte Case 1 rows: Monaco Grand Prix
step	expr	Case == 1 1 rows: Monaco Grand Prix
step	untyped	first Monaco Grand Prix round 6 date 2008-05-25
step	untyped	first types year::Int64, round::Int64, circuitid::Int64, token::String, name::String, created_at::ZonedDateTime, raceid::Int64, updated_on::Date, date::Date
step	untyped	list 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	untyped	values 1 rows: round::Int64, name::String; Monaco Grand Prix 6
step	func	Abs/Round 2 rows: Monaco Grand Prix 4 6, Brazilian Grand Prix 8 18
step	func	Abs == 4 1 rows: Monaco Grand Prix
step	func	Count/Sum 1 rows: 2008 2 24
step	func	Upper(Lower) 2 rows: MONACO GRAND PRIX, BRAZILIAN GRAND PRIX
step	func	Case then F 2 rows: Monaco Grand Prix 6, Brazilian Grand Prix 0
step	subquery	circuitid__@in query 1 rows: Monaco Grand Prix
step	subquery	Exists OuterRef 1 rows: Brazilian Grand Prix
step	subquery	NotExists OuterRef 1 rows: Monaco Grand Prix
step	subquery	Subquery OuterRef column 2 rows: Monaco Grand Prix at Circuit de Monaco, Brazilian Grand Prix at Autódromo José Carlos Pace
step	subquery	circuitid == Subquery 1 rows: Brazilian Grand Prix
step	subquery	round == Subquery OuterRef 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	join	order_by path 2 rows: Brazilian Grand Prix at Autódromo José Carlos Pace, Monaco Grand Prix at Circuit de Monaco
step	join	order_by -alias 2 rows: Monaco Grand Prix at Circuit de Monaco, Brazilian Grand Prix at Autódromo José Carlos Pace
step	join	CTE column 2 rows: Monaco Grand Prix 1, Brazilian Grand Prix 1
step	join	CTE filter 1 rows: Brazilian Grand Prix 1
step	join	RowNumber partition 2 rows: Monaco Grand Prix 1, Brazilian Grand Prix 2
step	join	Rank order 2 rows: Brazilian Grand Prix 1, Monaco Grand Prix 2
step	cte	Subquery 2 rows: Monaco Grand Prix 2008, Brazilian Grand Prix 2008
step	cte	Exists 2 rows: Monaco Grand Prix false, Brazilian Grand Prix true
step	cte	RowNumber 2 rows: Monaco Grand Prix 1, Brazilian Grand Prix 2
step	cte	Case 2 rows: Monaco Grand Prix 0, Brazilian Grand Prix 1
step	cte	Cast 2 rows: Monaco Grand Prix 6, Brazilian Grand Prix 18
step	cte	F arithmetic 2 rows: Monaco Grand Prix 7, Brazilian Grand Prix 19
step	cte	Case over a list 2 rows: Monaco Grand Prix 0, Brazilian Grand Prix 1
step	hops	2 hops 1 rows: stop 1 in Monaco
step	hops	3 hops 1 rows: Renault from None
step	hops	reverse 2 rows: Autódromo José Carlos Pace 2008, Circuit de Monaco 2008
step	lookup_more	date__@yyyy_mm 1 rows: Monaco Grand Prix
step	lookup_more	round__@ne 1 rows: Brazilian Grand Prix
step	lookup_more	round__@nin 1 rows: Brazilian Grand Prix
step	lookup_more	Qor(Q) 1 rows: Monaco Grand Prix
step	qor_many	Qor of 40 literal arguments 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	qor_many	Qor by push! over 42 pairs 1 rows: Monaco Grand Prix
step	page	page(1) 1 rows: Brazilian Grand Prix
step	page	page(1, 1) 1 rows: Monaco Grand Prix
step	page	limit offset 1 rows: Monaco Grand Prix
step	aggregate	Count distinct/Max/Avg/Min 1 rows: 2008 2 18 12.0 6
step	aggregate	Sum(Case) 1 rows: 2008 1
step	aggregate	distinct 1 rows: 2008
step	aggregate	ToChar -alias 2 rows: Brazilian Grand Prix 2008-11, Monaco Grand Prix 2008-05
step	aggregate	CTE INNER 1 rows: Brazilian Grand Prix 1
step	engine_read	…                                (4 lines, each engine's own: see "The read shapes applications use most")
step	count	round__@gt 2; circuitid__country 1; year 1900 0
step	exists	year 2008 true; year 1900 false
step	tables	columntable of list(T) name, round: Monaco Grand Prix, Brazilian Grand Prix; rounds 6, 18
step	elapsed_ms	1
```

Build and run it like the full entry, from the repository root:

```
julia --project=test/trim test/trim/prep.jl run
julia --project=test/trim test/trim/read.jl run          # the JIT control: boot, 1 row, the read steps

mkdir -p build && cd build
JULIA_CPU_TARGET=native juliac --project ../test/trim --output-exe read \
  --trim=unsafe-warn --experimental ../test/trim/read.jl 2>&1 | tee build.log
cd .. && julia --project=test/trim test/trim/prep.jl run && build/read run
```

The two entries `include` the same `steps.jl`, so a step prints the same line in both binaries and
fails with the same exit code (1 boot, 2 write, 3 read, 10 a comparison filter, 11 an `order_by`, 13 one of the
other lookups, 14 an expression comparison, each when it raises or does not return the rows it picks out; `main.jl` exits 6 when a create it expects
PormG to refuse is not refused with an `InvalidValueError`, 7 when its update and 8 when its delete
raises or the read after it does not show the change, and 9 when its `bulk_insert` raises, counts other
than 2 rows, or the read after it does not return them, and 12 when its `bulk_insert` with an invalid row is not
refused with an `InvalidValueError` or writes a row, 15 when its `bulk_update` and 16 when its `update_or_create`
raises, the read after it does not show the change, or the delete that undoes it does not remove its rows). 17 when an untyped read raises or returns other rows, 18 when
`get_or_create` raises, does not insert and then find its row, or the delete after it does not remove it. 55 when a
create through a `.copy()` of a handler `create` wrote through raises or its two rows are not read back and removed
(#1684). 19 when a
function read (a number function, an aggregate, a nested function or a `Case` whose `then` is an `F`) raises or returns
other rows, 20 when a subquery read (`__@in` a queryset, `Exists`, a `Subquery` with or without `OuterRef`) does, 21 when a
join, CTE or window read (`values`/`order_by` across a join, a `.with(...)` column in a projection and a filter, `RowNumber`/`Rank`
over a partition and an order) does, 26 when a CTE read over a body the typed copy and the CTE typing take (a
`Subquery`, `Exists`, `RowNumber`, `Case`, `Cast` or `F` column, and a `Case` over a list) does. 22 when the cascading delete raises, leaves a pit stop of the deleted race,
does not clear the driver's debut race, reports other counts, or changes the rows `prep.jl` seeded. 24 when the
user transactions do not commit or roll back as their typed reads expect, and 25 when `close_all!()` leaves a
connection held or its driver handle open (`main.jl` and the server variants; see "Transactions and closing the
pools"). 27 to 30 are the write residue's steps (see "The write residue"). The Postgres.jl variant also exits
23 when one of its connection shapes fails. 33 to 36 are the steps of #1599's layers 1 to 3: a second key, models
loaded with `@import_models`, a nested transaction and a read on a spawned task (see "How an application starts"). 37 to 41 are the read shapes applications use most: relation hops, the remaining lookups and `Q`/`Qor`, paging,
aggregates, and the reads each engine answers its own way (see "The read shapes applications use most"). 42 to 46 are the terminals applications use most: `count()`, `exists()`, a locking read in a transaction, a raw `fetch`,
and typed rows into a table sink (see "The terminals applications use most"). 47 to 49 are the writes applications use most (see "The writes
applications use most").

**The `tasks` run** (`build/read <run dir> tasks`) adds two steps after the read, for the pool's
long-lived tasks: a task body a trimmed image never compiled dies silently, so only running it shows
it works (#1599 layer 2).

- `reap`: the binary boots with `idle_timeout = 1`, leases two connections so the pool
  (`pool_size = 1`) opens an overflow slot, gives both back, and waits for the background reaper to
  close the idle one. The reaper sweeps every 15 s, so the step takes about that long. Exit 4 if no
  sweep closes it within 40 s.
- `close`: a slow statement started with `fetch_async` is still on the SQLite worker when
  `close_pool!(pool; drain_seconds = 0)` runs, so the pool defers the handle's close until the
  statement ends (#327). Exit 5 if the close was not deferred or the handle is still open after 60 s.

```
julia --project=test/trim test/trim/prep.jl run-tasks && build/read run-tasks tasks
...
step	reap	closed 1 idle overflow connection after 15079 ms
step	close	deferred, the handle closed 707 ms after the pool
```

It is a separate run, not part of the default one, because it adds about 20 s.

**The workflow** (`.github/workflows/trim.yml`, named `Trim (juliac)`) builds this entry with the
Julia and JuliaC versions above, runs the binary under a 300 s timeout, and fails unless it exits 0
and prints the `row` line and the read-step lines above (`TRIM_READ_LINES` in the workflow). The untyped read's
lines name each cell's type, which is each engine's own, so every job checks them, and `get_or_create`'s, against
the lines its own JIT control printed (`tools/same_lines.sh`). It then makes the `tasks` run, which fails unless it exits 0 with
both its lines. The timeout is there because a task body the image never compiled
dies silently, so a broken binary hangs rather than crashes (#1788). The verifier's rows are
reported, never checked: the step lines of both runs, `rows.py` and `classify.py --layers` go to the
job summary, and the build log, both tables and the step lines are uploaded as the `trim-read-only`
artifact. It runs nightly, by hand
(`workflow_dispatch`), and on a pull request that changes `test/trim/`, the workflow file, one of the three
driver extensions the jobs build, or `src/querybuilder/deletion.jl` (the deletion collector the containers entry's
unfiltered delete reaches, #1971). It does not run on every pull request: a trimmed build takes several minutes.
Any other change in `src/` that could break a trimmed entry is checked by running the workflow by hand on the
branch, or by the next nightly run.
The fixture's `Manifest.toml` is not committed, so each run resolves the latest SQLite.jl and its
dependencies, except LazyJLLWrappers (above): a red nightly with no PormG change between it and the last green one may be an upstream
release, and the job's `Instantiate the fixture` step prints the versions it resolved.

## The read shapes applications use most

The read steps of #1599 layer 5 that the shapes applications use most add, in every entry, after `cte` and before
any write (`tools/reads.jl`), over the rows every `prep.jl` seeds. Each is checked by its typed rows:

- `hops` (exit code 37): `values()` two hops forward (a pit stop's race's circuit), three hops forward (a
  constructor's parent's parent's home circuit, through the self-referential key twice) and one reverse hop (a
  circuit's races, `race__year`).
- `m2m` (exit code 56, every entry; #1689): `Race.drivers`, a many-to-many through `Result` (`db/models.jl`), read
  forward (`drivers__surname`), backward from a driver (`races__year`) and projected backward (`values("race" =>
  "races__name")`), over the one result every `prep.jl` seeds (Piquet in the 2008 Monaco Grand Prix).
- `lookup_more` (exit code 38): `__@yyyy_mm`, `__@ne`, `__@nin`, and `Qor` over a lookup and a nested `Q`.
- `qor_many` (exit code 51, #1838 residue): `Qor` with 40 literal arguments of mixed types (pairs of an integer, a
  string, a float and a date, and a nested `Q`), and a `Qor` built from a run-time `Vector{Pair{String,Int64}}` by
  `push!`, the way an application builds one from a list. Not `Qor(v...)`: a splat whose length is known only at run
  time is a call `juliac --trim` refuses (`_apply_iterate` into a function, whatever the vector's element type), so a
  trimmed application builds the `Qor` by `push!` over a vector of concrete pairs.
- `copy` (exit code 54, every entry; #1684): `.copy()` of a handler filtered on 2008 and ordered by date, the copy
  changed (`round__@gt`, `order_by("-round")`, a `values` projection) and both read typed; then the original filtered
  again and the copy read once more; then a handler that already projects (`values("name", "round")`), copied and the
  copy filtered. The original reads the two seeded races, the copy the Brazilian one (the Monaco one for the projected
  copy), and neither sees the other's calls: the copy is made at the query's types, not through `deepcopy`'s walk.
- `page` (exit code 39): `order_by("-date")` with `page(1)`, `page(1, 1)`, and `limit(1).offset(1)`.
- `aggregate` (exit code 40): `Count(distinct = true)`, `Max`, `Avg` and `Min` grouped by year;
  `Sum(Case(When(...), default = 0))`; `distinct()`; `ToChar` ordered by its alias; a CTE joined with
  `join_type = "INNER"`.
- `having` (exit code 57, every entry; #1846): a filter on an aggregate alias, which renders in `HAVING`: a `Count`
  grouped by year and filtered by its alias (`n__@gt`, once matching and once not), a `Sum` filtered by its alias
  (`s__@gte`), and the alias given text, refused before any SQL with the JIT's `InvalidValueError` (the line is its type
  and text, the same on every engine), and given a `DateTime`, which no number formatter takes, refused the same way
  (#1851; it raised a raw `MethodError` from the formatter).
- `engine_read` (exit code 41): the reads each engine answers its own way. `__@regex`, `__@iregex` and
  `__@iunaccent_contains` are PostgreSQL's only (`docs/src/backends.md`), and `Extract("date", "EPOCH")`, which SQLite
  does not have, reads as a `Decimal` (the width-less decimal the call means). An engine without one refuses it
  before any SQL with `BackendCapabilityError`, and the line is the refusal's text. On PostgreSQL,
  `__@iunaccent_contains` needs the `unaccent` extension and PormG's `public.immutable_unaccent` wrapper in the database,
  which `migrate` installs when `connection.yml` names the extension; the Postgres.jl `prep.jl` runs the same install
  step (#1838 decision 1). A database without them still records the step as `not run: the database has no unaccent
  function (SQLSTATE 42883)`. A job checks these lines against its own JIT control (`tools/same_lines.sh`).

```
step	engine_read	name__@regex refused: The regex lookup needs POSIX regular-expression matching (`~`, `~*`), which SQLite does not support (supported on PostgreSQL). …
step	engine_read	name__@iregex refused: The iregex lookup needs … which SQLite does not support (supported on PostgreSQL). …
step	engine_read	name__@iunaccent_contains refused: The iunaccent_contains lookup needs the `unaccent` extension, which SQLite does not support (supported on PostgreSQL).
step	engine_read	Extract EPOCH refused: Unsupported extract part for SQLite: EPOCH
```

and on PostgreSQL (Postgres.jl):

```
step	engine_read	name__@regex: Monaco Grand Prix
step	engine_read	name__@iregex: Brazilian Grand Prix
step	engine_read	name__@iunaccent_contains: Autódromo José Carlos Pace
step	engine_read	Extract EPOCH: Monaco Grand Prix 1211673600, Brazilian Grand Prix 1225584000
```

MySQL refuses the three lookups as SQLite does and reads `EPOCH` as PostgreSQL does.

- `lookup_refusal` (exit code 50, the write entries; #1838 decision 2): the JSON (`__@jcontains`, `__@has_key`,
  `__@has_any_keys`, `__@has_keys`) and network (`__@net_contained`, …, `__@family`, `__@prefixlen`) lookups over
  `CarTelemetry`, which only PostgreSQL has. The Postgres.jl `prep.jl` creates its table and seeds one row, and each
  line is the rows a lookup matches. SQLite and MySQL refuse each before any SQL through the renderer's barrier, and
  the line is the refusal's type and text. A job checks these lines against its own JIT control
  (`tools/same_lines.sh`).
- `array_lookup` (exit code 53, the write entries; #1844): `__@acontains`, `__@contained_by` and `__@overlap` over
  `CarTelemetry.pit_laps`, an `ArrayField(IntegerField())`. On PostgreSQL the line is the rows each matches over the
  seeded row (`pit_laps = [12, 31]`), checked by the job; SQLite and MySQL refuse each with `BackendCapabilityError`
  (`An ArrayField value cannot be bound on SQLite: …`). Checked against each job's JIT control (`tools/same_lines.sh`).
- `filter_refusal` (exit code 52, every entry; #1844): three filter values PormG refuses before any SQL, each located by
  `_locate_filter_refusal`: `"year" => "abc"`, `"date" => "not a date"` and `"date__@year" => "abc"`. The line is the
  `InvalidValueError`'s text, the same on every engine (`year: InvalidValueError: Error in filter, field `year`
  (INTEGER): The value is not a valid number`); a trimmed image that cannot locate a refusal prints `MethodError`
  instead. Checked against each job's JIT control.
- `showerror` (no step of its own, every entry; #1613): every refusal and error a step catches on purpose is also printed
  through `showerror`, at its concrete type (`tools/errors.jl`), its whole text on one line (each newline written `\n`),
  tagged with the step that caught it. A job checks these lines against its own JIT control (`tools/same_lines.sh`), so
  a trimmed binary must print each message exactly as the JIT does.

```
step	lookup_refusal	payload__@has_key: BackendCapabilityError: The @has_key lookup (JSONB ?) needs JSONB containment and key operators (`@>`, `?`, `?|`, `?&`), which SQLite does not support (supported on PostgreSQL).
step	lookup_refusal	pit_ip__@family: BackendCapabilityError: The @family lookup (inet family()) needs network address types (`inet`, `cidr`), which SQLite does not support (supported on PostgreSQL).
```

and on PostgreSQL (Postgres.jl), `<lookup>: 1 rows` for each but `pit_ip__@net_contains` (`0 rows`: the seeded
address does not strictly contain itself).

## The terminals applications use most

The steps of #1599 layer 6 (`tools/terminals.jl`), after `engine_read` and before any write:

- `count` (exit code 42): `count()` over a filter, across a join and over no row. `count()` returns the integer the
  driver read, untyped: the step states its type, `count()::Int`, as a trimmed program states a typed read's row type.
- `exists` (exit code 43): `exists()` for a filter that matches and one that does not. Its answer is inferred `Bool`
  (#1839 decision 2), so the step states no type: the binary relies on the inferred one.
- `lock` (exit code 44, the write entries): `select_for_update(of = ("self",))` as a user read inside
  `run_in_transaction`. SQLite renders no lock clause (its transaction holds the write lock), the servers `FOR UPDATE`.
- `raw_fetch` (exit code 45, the write entries): the raw `fetch` hatch with the backend's own markers (`raw_marker(i)`:
  `?` on SQLite and MySQL, `$i` on PostgreSQL), an `UPDATE` that moves the 2008 Monaco race's round by +100 and,
  inside a transaction, the one that moves it back, each checked by a typed read. The hatch returns the driver's own
  result, untyped and of another type on each engine, so the step reads the effect through the ORM.
- `tables` (exit code 46): typed rows (`list(T)`) handed to `Tables.columntable`, a `NamedTuple` of typed vectors, as
  `DataFrame(rows)` reads them. The fixture depends on `Tables` directly, as an application would. A query handed to a
  sink itself (`Tables.columntable(query)`, `query |> DataFrame`) does not run trimmed: its columns' types are decided
  by the result, at run time.
- `interrupt` (exit code 58, the full entry; `steps.jl`): a Ctrl-C during a statement (#1723). A recursive CTE that
  runs for about 30 s, an `InterruptException` thrown into the task awaiting it half a second in, and a count on the
  same pool afterwards. The await must raise the bare `InterruptException`, never a `DatabaseError` wrapping it, the
  interrupted statement's connection must come back to the pool (the recovery runs in the background), and the count
  must answer on it, so the pool still holds one connection at `close_all`.

```
step	count	round__@gt 2; circuitid__country 1; year 1900 0
step	exists	year 2008 true; year 1900 false
step	lock	select_for_update(of = self) 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	raw_fetch	update +100: rounds 18, 106; in a transaction -100: rounds 6, 18
step	tables	columntable of list(T) name, round: Monaco Grand Prix, Brazilian Grand Prix; rounds 6, 18
```

## The writes applications use most

The steps of #1694 (#1599 layer 7), in the write entries, after `bulk_conflict` (`tools/writes.jl`):

- `bulk_table` (exit code 47): `bulk_insert` of two races from a column table (a `NamedTuple` of vectors, the shape a
  `DataFrame` hands a bulk writer) whose columns are named otherwise than the fields, through `columns = ["yr" =>
  "year", …]`, then `bulk_update` of their rounds matched on `year` under two `filters=` pairs, each checked by a typed
  read; the step deletes the two races.
- `returning_refused` (exit code 48, the Postgres.jl entry only): `prep.jl` creates a trigger that skips the insert of a
  race named "Skipped Grand Prix", so `create` meets an `INSERT … RETURNING` that returns no row. It raises
  `StatementError` (a raw `BoundsError` before), and no row is written. Only PostgreSQL reads a created row from
  `RETURNING`.
- `time` (exit code 61, the Postgres.jl entry only, #2004): a raw `fetch` of three `time` values, read whole by the parser
  PormG registers with Postgres.jl, and of `24:00:00`, refused with `StatementError`.
- `server_text` (exit code 62, the Postgres.jl entry only, #2041): a raw `fetch` of two values each of `numeric`, `timestamp`
  and `timestamptz`: one PormG reads by its bytes, and one it gives to the regex reader.
- `delete_rules` (exit code 49): `prep.jl` seeds a `Result` of the Monaco race by its driver. Deleting the race
  (`Result.raceid`, `PROTECT`) and the driver (`Result.driverid`, `RESTRICT`) is refused with `ProtectedError` before
  any row is deleted, and both stay; deleting a season clears the next season's reference to it (`Season.previousid`,
  `SET_NULL` on its own table). The step deletes the seasons it made.
- Two more `bulk_refusal` lines: a `columns=` name the model has no field for, bare and as a pair's target, refused with
  `UnknownFieldError` (a raw `KeyError` before).
- One more `bulk_refusal` line (#1841): a `bulk_update` of `Season` whose every field is a key (`columns = ["year"]`,
  `match_on = ["seasonid"]`, `filters = ["year" => 2012]`), refused with `QueryBuildError` before any SQL (an empty
  `SET` list sent to the server before). On `Season`, not `Race`: a race's `auto_now` field is always set.

```
step	bulk_table	columns= pairs: 2 rows: 2040 round 6, 2041 round 7; two filters= pairs: 2 rows: 2040 round 16, 2041 round 17; removed 2
step	returning_refused	create: StatementError: create: the statement returned no race row: a trigger or rule may have skipped it.; 0 written
step	time	three read whole; 24:00:00 StatementError
step	delete_rules	PROTECT: refused with ProtectedError (result.raceid); RESTRICT: refused with ProtectedError (result.driverid); kept 1 race, 1 driver, 1 result
step	delete_rules	SET_NULL: deleted 1, 2031 previous none
```

## The write residue (#1694)

Every write entry runs six more steps after the cascading delete (`tools/writes.jl`), seven on MySQL, each deleting
what it wrote (`bulk_conflict` and `bulk_returning` also move the race table's sequence past their explicit ids):

- `bulk_update_more` (exit code 27): two bulk-inserted races updated through `filters = ["year" => 2010]`
  (only the 2010 row matches) and then through two `match_on=` keys, `year` and `round`, read back typed and
  deleted.
- `set_default` (exit code 28): a circuit of the step's own and a constructor whose home it is; deleting the
  circuit sets the constructor's `home_circuitid` back to `DEFAULT_CIRCUIT_ID` (`db/models.jl`, seeded by each
  `prep.jl` with that fixed id), and the constructor is deleted.
- `self_cascade` (exit code 29): a chain of four constructors (each `parentid` the one before); deleting the
  first deletes the other three through the collector's walk of the table's own key (#1377), and the chain
  `prep.jl` seeds (Toleman, Benetton, Renault) is left as it was.
- `bulk_refusal` (exit code 30): twenty-six inputs the bulk writers refuse before any SQL, one line each with
  the refusal's type and text. The job compares these lines with its JIT control's (`tools/same_lines.sh`),
  since a refusal's text can name engine-specific details.
- `bulk_conflict` (exit code 31): `bulk_insert` with `on_conflict=`, over races with explicit ids far above any id
  a sequence gives in the fixture. One race is written first. An upsert over it and a new race (`action =
  :update`, target `raceid`, `set` `round`) updates the first and inserts the second (`update 2 rows; rounds 7, 6`).
  A skip over the second and a third (`action = :nothing`, target `raceid`) leaves the second as it was and
  inserts the third (`nothing 1 rows; rounds 7, 6, 6`). Each is read back typed, and the three races are
  deleted. A write with explicit keys resyncs the table's sequence, so this step also runs SQLite's
  `sqlite_sequence` reads and PostgreSQL's catalog reads and `setval`.
- `bulk_returning` (exit code 59, #1836): `bulk_insert` with a typed `returning = T`, whose rows are a `Vector{T}`
  the program declares. On SQLite and PostgreSQL, two races with no id and `returning = RaceReturned` (a struct whose
  `round::Int32` takes SQLite's `Int64` by the integer-width rule): their ids are the rows a typed read finds. On every
  engine, over races with explicit ids: an upsert with `returning = @NamedTuple{raceid::Int64, round::Int64}`
  (`update: 0:7, 1:6`, ids relative to the first), a skip with `returning = Union{Missing, …}` whose skipped row is
  `missing` (`nothing 1 rows: missing, 2:6`), the refusal of `returning = T` under DO NOTHING (a `bulk_refusal`
  line), and a driver with no debut race read back as `nothing`. Everything it wrote is deleted.
- `preallocated_keys_refusal_step` (exit code 32, the MySQL entry only; its lines are tagged `bulk_refusal`): a
  `bulk_insert` with `returning = ["raceid"]` and no id, and the same with the typed `returning = RaceReturned`,
  whose key MySQL cannot draw before the INSERT, refused with the `BackendCapabilityError` the JIT raises. The name
  list's executed rows do not run trimmed on any engine (`docs/src/static_compilation.md`); the typed form's do.

## How an application starts

The steps of #1599 layers 1 to 3, the boot an application has under the JIT, as a trimmed binary can run it:

- `imported` (exit code 34, `main.jl` only, `steps.jl`, run from the repository root: `register_connection` refuses a
  key that names a folder in the working directory, and `test/trim/` holds `db/`): the models of `TrimF1.Imported` (`src/TrimF1.jl`), which
  reads `db/connection.yml` with `load_many` and loads `db/models.jl` with `@import_models`, both in its module
  body, as most applications do. That body runs when the package is precompiled, under the JIT, and each model keeps
  the key its folder had (`db`). The binary reads no YAML: the step registers `db` in code on the run directory's
  file and reads the Monaco races through those models with no `set_models` call, then again through
  `Base.invokelatest`, and closes the key's pool. The server variants build no package, so they do not run it.
- `keys` (exit code 33, every write entry, `tools/connections.jl`): a second key, `f1_ro`, on the same database,
  registered with writes off. The Monaco races read through either key are the same race, a `create` through
  `f1_ro` is refused with `WritesDisabledError` before any SQL, and the key's pool is closed.
- `nested_transaction` (exit code 35, every write entry, `tools/connections.jl`, after `transaction`): a
  `run_in_transaction` block that calls a function opening its own block on the same key (a savepoint), both
  races committed; then one whose inner block raises `TrimRollback`, caught by the outer block, so only the inner
  race is rolled back. Typed reads check each, and the step deletes the races it kept.
- `spawned` (exit code 36, every write entry, `tools/connections.jl`): the two 2008 races read on a task
  `Threads.@spawn` starts, then on one `@async` starts. The task's closure captures the year, an argument, since a
  task over a captured constant is never compiled (#1794). With `JULIA_NUM_THREADS=2` the `@spawn` read runs on
  another thread; the CI jobs run with one.

```
step	imported	@import_models 1 rows: 2008 Monaco Grand Prix; invokelatest 1 rows
step	keys	1 rows on f1, 1 on f1_ro; a create on f1_ro refused with WritesDisabledError
step	nested_transaction	committed 2 seen inside, 2 after; inner rolled back on TrimRollback, kept 2020; removed 3
step	spawned	@spawn 2 rows: Monaco Grand Prix, Brazilian Grand Prix; @async 2 rows: Monaco Grand Prix, Brazilian Grand Prix
```

## Transactions and closing the pools

Every write entry (`main.jl` and the two server variants) runs `transaction` (exit code 24,
`tools/connections.jl`) after the cascading delete: a `run_in_transaction(KEY) do … end` block creates the 2016
race and reads it inside; an `atomic(KEY) do … end` block creates the 2017 race and raises the app's own
`TrimRollback`, which must reach the caller. Typed reads then see the 2016 race and no 2017 race, and the step
deletes the 2016 race again. `close_all` (exit code 25) is the last step: `close_all!()`, as PormG's exit hook
calls it, since a trimmed binary runs no `atexit` hook, checked by the key's pool holding a connection before
and none after. The read-only entry writes nothing, so it runs neither; its `tasks` run closes its pool through
`close_pool!` (`close` step).

## The full entry's CI job

The workflow's `Trimmed write (SQLite)` job builds `main.jl` the same way, seeds a fresh run directory
with `prep.jl`, and runs the binary under the same 300 s timeout. It fails unless the binary exits 0
and prints each of these lines, as its JIT control prints them:

```
step	imported	@import_models 1 rows: 2008 Monaco Grand Prix; invokelatest 1 rows
step	keys	1 rows on f1, 1 on f1_ro; a create on f1_ro refused with WritesDisabledError
step	refused	InvalidValueError: …        (twice: the invalid date, then the Bool name)
step	compare	date__@gte 1 rows: Brazilian Grand Prix
step	compare	round__@lt 1 rows: Monaco Grand Prix
step	order	date: Monaco Grand Prix, Brazilian Grand Prix
step	order	-date: Brazilian Grand Prix, Monaco Grand Prix
step	lookup	round__@gt 1 rows: Brazilian Grand Prix
step	lookup	round__@lte 1 rows: Monaco Grand Prix
step	lookup	date__@range 1 rows: Monaco Grand Prix
step	lookup	round__@in 1 rows: Monaco Grand Prix
step	lookup	name__@in 1 rows: Brazilian Grand Prix
step	lookup	date__@isnull false 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	lookup	date__@isnull true 0 rows: none
step	lookup	name__@icontains 1 rows: Brazilian Grand Prix
step	lookup	name__@contains 1 rows: Monaco Grand Prix
step	expr	year__@gt F(round) + 2000 1 rows: Monaco Grand Prix
step	expr	F(round) + 1 == 19 1 rows: Brazilian Grand Prix
step	expr	Extract(date, month) == 11 1 rows: Brazilian Grand Prix
step	expr	date__@year 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	expr	round__@gte Case 1 rows: Monaco Grand Prix
step	expr	Case == 1 1 rows: Monaco Grand Prix
step	func	Abs/Round 2 rows: Monaco Grand Prix 4 6, Brazilian Grand Prix 8 18
step	func	Abs == 4 1 rows: Monaco Grand Prix
step	func	Count/Sum 1 rows: 2008 2 24
step	func	Upper(Lower) 2 rows: MONACO GRAND PRIX, BRAZILIAN GRAND PRIX
step	func	Case then F 2 rows: Monaco Grand Prix 6, Brazilian Grand Prix 0
step	subquery	circuitid__@in query 1 rows: Monaco Grand Prix
step	subquery	Exists OuterRef 1 rows: Brazilian Grand Prix
step	subquery	NotExists OuterRef 1 rows: Monaco Grand Prix
step	subquery	Subquery OuterRef column 2 rows: Monaco Grand Prix at Circuit de Monaco, Brazilian Grand Prix at Autódromo José Carlos Pace
step	subquery	circuitid == Subquery 1 rows: Brazilian Grand Prix
step	subquery	round == Subquery OuterRef 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	join	order_by path 2 rows: Brazilian Grand Prix at Autódromo José Carlos Pace, Monaco Grand Prix at Circuit de Monaco
step	join	order_by -alias 2 rows: Monaco Grand Prix at Circuit de Monaco, Brazilian Grand Prix at Autódromo José Carlos Pace
step	join	CTE column 2 rows: Monaco Grand Prix 1, Brazilian Grand Prix 1
step	join	CTE filter 1 rows: Brazilian Grand Prix 1
step	join	RowNumber partition 2 rows: Monaco Grand Prix 1, Brazilian Grand Prix 2
step	join	Rank order 2 rows: Brazilian Grand Prix 1, Monaco Grand Prix 2
step	cte	Subquery 2 rows: Monaco Grand Prix 2008, Brazilian Grand Prix 2008
step	cte	Exists 2 rows: Monaco Grand Prix false, Brazilian Grand Prix true
step	cte	RowNumber 2 rows: Monaco Grand Prix 1, Brazilian Grand Prix 2
step	cte	Case 2 rows: Monaco Grand Prix 0, Brazilian Grand Prix 1
step	cte	Cast 2 rows: Monaco Grand Prix 6, Brazilian Grand Prix 18
step	cte	F arithmetic 2 rows: Monaco Grand Prix 7, Brazilian Grand Prix 19
step	cte	Case over a list 2 rows: Monaco Grand Prix 0, Brazilian Grand Prix 1
step	hops	2 hops 1 rows: stop 1 in Monaco
step	hops	3 hops 1 rows: Renault from None
step	hops	reverse 2 rows: Autódromo José Carlos Pace 2008, Circuit de Monaco 2008
step	lookup_more	date__@yyyy_mm 1 rows: Monaco Grand Prix
step	lookup_more	round__@ne 1 rows: Brazilian Grand Prix
step	lookup_more	round__@nin 1 rows: Brazilian Grand Prix
step	lookup_more	Qor(Q) 1 rows: Monaco Grand Prix
step	qor_many	Qor of 40 literal arguments 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	qor_many	Qor by push! over 42 pairs 1 rows: Monaco Grand Prix
step	page	page(1) 1 rows: Brazilian Grand Prix
step	page	page(1, 1) 1 rows: Monaco Grand Prix
step	page	limit offset 1 rows: Monaco Grand Prix
step	aggregate	Count distinct/Max/Avg/Min 1 rows: 2008 2 18 12.0 6
step	aggregate	Sum(Case) 1 rows: 2008 1
step	aggregate	distinct 1 rows: 2008
step	aggregate	ToChar -alias 2 rows: Brazilian Grand Prix 2008-11, Monaco Grand Prix 2008-05
step	aggregate	CTE INNER 1 rows: Brazilian Grand Prix 1
step	engine_read	…                                (4 lines, each engine's own: see "The read shapes applications use most")
step	lookup_refusal	…                             (11 lines, each engine's own: see "The read shapes applications use most")
step	count	round__@gt 2; circuitid__country 1; year 1900 0
step	exists	year 2008 true; year 1900 false
step	lock	select_for_update(of = self) 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	raw_fetch	update +100: rounds 18, 106; in a transaction -100: rounds 6, 18
step	tables	columntable of list(T) name, round: Monaco Grand Prix, Brazilian Grand Prix; rounds 6, 18
step	interrupt	the await raised InterruptException; the connection came back; the next read counted 2 races
step	write	ok
step	query	2 rows
step	row	1 2008 Monaco Grand Prix 2008-05-25
step	row	3 2009 Monaco Grand Prix 2009-05-24
step	update	1 rows; round 7
step	delete	1 rows; 1 left
step	bulk	2 rows; 2 read back
step	bulk_refused	InvalidValueError: Error in bulk_insert, row 2 for model race, field `date`: The date is invalid: it is not a calendar date in the format YYYY-MM-DD (from column date). Suggested fix: pass a Date, DateTime, ZonedDateTime, or a YYYY-MM-DD string
step	bulk_refused	0 rows written; 1 Monaco races
step	bulk_update	2 rows; rounds 7, 8
step	update_or_create	first created true; second created false; round 7
step	get_or_create	first created true; second created false; round 6; year::Int64, round::Int64, circuitid::Int64, token::String, name::String, created_at::ZonedDateTime, raceid::Int64, updated_on::Date, date::Date
step	cascade	3 rows; pitstop 2, race 1
step	cascade	0 pit stops left; 1 driver, debut none
step	cascade	seeded 1 pit stop, 1 driver; kept
step	transaction	committed 1 seen inside, 1 after; rolled back on TrimRollback, 0 left; removed 1
step	nested_transaction	committed 2 seen inside, 2 after; inner rolled back on TrimRollback, kept 2020; removed 3
step	spawned	@spawn 2 rows: Monaco Grand Prix, Brazilian Grand Prix; @async 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	close_all	1 open before, 0 after; the handle closed
```

The `func` lines follow the `expr` lines, the `subquery` lines the `func` lines, and the `join` lines the `subquery` lines; the `untyped` lines, between them, are checked against the JIT control's. On a non-zero exit, the job's error names what each exit code means (1 boot, 2 write, 3 read, 6 a
create was not refused with an `InvalidValueError`, 7 update, 8 delete, 9 `bulk_insert`, 10 a comparison
filter, 11 an `order_by`, 12 a `bulk_insert` row not refused with an `InvalidValueError`, or a row written, 13 one of the other lookups, 14 an expression comparison, 15
`bulk_update`, 16 `update_or_create`, 17 an untyped read, 18 `get_or_create`, 19 a function read, 20 a subquery read, 21 a join, CTE or window read, 22 a cascading delete, 24 a user transaction, 25 `close_all!`, 124 timed out). The written row is raceid 3: `prep.jl` seeds the Monaco race (1) and the
Brazilian one (2) first. The rows are reported as in the read-only job, in the
job summary and the `trim-full` artifact, never checked. It is a job of its own so the two SQLite
builds run side by side. Its triggers are the workflow's, which include `ext/PormGSQLiteExt.jl`, the
extension both SQLite jobs build. A change under `src/` that could break the trimmed write is checked
by running the workflow by hand on the branch, or by the next nightly run.

## The containers entry (#1971)

`tables.jl` probes the containers an application keeps typed rows in instead of a `DataFrame`, on SQLite and the
fixture's models (`tools/containers.jl`). Its run directory is seeded by `prep.jl`, then `prep_tables.jl`, which creates
the scratch tables `ResultCopy` and `ResultTally` (keyless) and five results of the 2008 Brazilian Grand Prix beside the
Monaco one `prep.jl` seeds. Every step runs, and the exit code is the first that failed (70 rows, 71 the `NamedTuple`
read, 72 the column table, 73 the `StructArray`, 74 the bulk writes, 75 the keyless delete):

1. `list(ResultRow)`, the 2008 results as a `Vector` of a struct, filtered and sorted;
2. the same read as `list(@NamedTuple{…})`, a Tables.jl row table as it is, equal row by row;
3. `Tables.columntable` of the `NamedTuple` read, read off its columns. The same call over the struct rows prints its
   own line, `columntable_struct`: in a trimmed binary it raises a `MethodError` in Tables.jl's row-to-column builder
   (`_buildcolumns` over a `RefValue{Any}`), reproduced with Tables.jl alone. The workflow checks that line, so the day
   Tables.jl's path trims it changes;
4. `StructArray(rows)`: `filter` the winners, `sort` by driver from the last, a column, and `StructArrays.components`;
5. `bulk_insert` into `ResultCopy` from a `Vector` of `NamedTuple`s, from its `Tables.columntable`, from its
   `StructArray`, and from a `StructArray` of a struct (a `Vector` of a struct is not a Tables.jl table), each read back
   with `list(T)`, compared, and emptied with `delete(allow_delete_all = true)`;
6. `bulk_insert` of the same races and positions into `ResultTally`, which has no primary key, read back, then
   `delete(allow_delete_all = true)`: a keyless root takes `delete_objects`' direct arm, a bare `DELETE FROM`, which
   `ResultCopy` never reaches.

The probe found one wall in PormG, fixed with it: the unfiltered delete read the collected query untyped
(`_entry_query`, `_entry_unfiltered`, `src/querybuilder/deletion.jl`). StructArrays is a dependency of `test/trim/Project.toml` only. The
`Trim (juliac)` workflow's `containers` job builds and runs it.

```
julia --project=test/trim test/trim/prep.jl run && julia --project=test/trim test/trim/prep_tables.jl run
julia --project=test/trim test/trim/tables.jl run          # the JIT control
cd build && JULIA_CPU_TARGET=native juliac --project ../test/trim --output-exe tables \
  --trim=unsafe-warn --experimental ../test/trim/tables.jl 2>&1 | tee build.log
```

## The MySQL variant

`mysql/` builds the same app with MySQL.jl in place of SQLite, to measure the MySQL extension
(`ext/PormGMySQLExt.jl`), which no SQLite build compiles. Its entry, `mysql/main.jl`, boots through
`register_connection("f1", "mysql://…"; adapter = "MySQL")` (#1769), so no YAML is read, and then
runs the typed read, the read steps of `tools/reads.jl`, then the single-row write of `tools/writes.jl` (#1614): Monaco's id by a typed
read, a create, the read back (2 rows), an update, a delete and a `bulk_insert` of two rows, each step the line the SQLite entry
prints. The server comes from environment variables (`tools/server.jl`), read at run time. With none of
them set it is `127.0.0.1:1`, where nothing listens, so no database is needed: under the JIT the read
raises `PoolConnectError`, and the binary stops there too.

The boot is in the entry, not in a package, because `juliac` builds a package from a copy of its own
directory, where `../db/models.jl` is not found. From the repository root:

```
julia --project=test/trim/mysql -e 'using Pkg; Pkg.instantiate()'
julia --project=test/trim/mysql test/trim/mysql/main.jl  # the JIT control: boot ok, PoolConnectError

mkdir -p build-mysql && cd build-mysql
JULIA_CPU_TARGET=native juliac --project ../test/trim/mysql --output-exe main \
  --trim=unsafe-warn --experimental ../test/trim/mysql/main.jl 2>&1 | tee build.log
./main
```

The scripts below read its `build.log` the same way.

### Against a MySQL server

| variable | default |
|---|---|
| `PORMG_TRIM_HOST` | `127.0.0.1` |
| `PORMG_TRIM_PORT` | `1` |
| `PORMG_TRIM_USER` | `f1` |
| `PORMG_TRIM_DATABASE` | `f1` |
| `PORMG_TRIM_PASSWORD` | `f1` |
| `PORMG_TRIM_TRUST_USER` | unset: the Postgres.jl variant's two connection shapes without a password are skipped (see that variant) |

The password is read from its variable only; the binary prints `host:port/database` and never the
user or the password. Give the fixture a database of its own (`pormg_trim`, say), never the
integration suite's F1 database: `mysql/prep.jl` empties the `circuit` and `race` tables before it
seeds them, and refuses a database whose name does not contain `trim`. The host goes into the URL as it
is, so an IPv6 address is not supported; use a name or an IPv4 address. With the variables exported, from
the repository root:

```
julia --project=test/trim/mysql test/trim/mysql/prep.jl  # PormG's DDL, two circuits, a Monaco and a Brazilian race
julia --project=test/trim/mysql test/trim/mysql/main.jl  # the JIT control: boot ok, the row, the write
build-mysql/main
```

Against a server the trimmed binary connects, binds the parameters, runs the statement and returns the
row its JIT control prints (#1599), then runs the write and `bulk_insert` (#1614):

```
step	main	entered
step	ext	true
step	server	127.0.0.1:3306/pormg_trim
step	boot	ok
step	query	1 rows
step	row	1 2008 Monaco Grand Prix 2008-05-25
step	keys	1 rows on f1, 1 on f1_ro; a create on f1_ro refused with WritesDisabledError
step	compare	date__@gte 1 rows: Brazilian Grand Prix
step	compare	round__@lt 1 rows: Monaco Grand Prix
step	order	date: Monaco Grand Prix, Brazilian Grand Prix
step	order	-date: Brazilian Grand Prix, Monaco Grand Prix
step	lookup	round__@gt 1 rows: Brazilian Grand Prix
step	lookup	round__@lte 1 rows: Monaco Grand Prix
step	lookup	date__@range 1 rows: Monaco Grand Prix
step	lookup	round__@in 1 rows: Monaco Grand Prix
step	lookup	name__@in 1 rows: Brazilian Grand Prix
step	lookup	date__@isnull false 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	lookup	date__@isnull true 0 rows: none
step	lookup	name__@icontains 1 rows: Brazilian Grand Prix
step	lookup	name__@contains 1 rows: Monaco Grand Prix
step	expr	year__@gt F(round) + 2000 1 rows: Monaco Grand Prix
step	expr	F(round) + 1 == 19 1 rows: Brazilian Grand Prix
step	expr	Extract(date, month) == 11 1 rows: Brazilian Grand Prix
step	expr	date__@year 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	expr	round__@gte Case 1 rows: Monaco Grand Prix
step	expr	Case == 1 1 rows: Monaco Grand Prix
step	untyped	first Monaco Grand Prix round 6 date 2008-05-25
step	untyped	first types year::Int32, round::Int32, circuitid::Int64, token::String, name::String, created_at::ZonedDateTime, raceid::Int64, updated_on::Date, date::Date
step	untyped	list 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	untyped	values 1 rows: round::Int32, name::String; Monaco Grand Prix 6
step	func	Abs/Round 2 rows: Monaco Grand Prix 4 6, Brazilian Grand Prix 8 18
step	func	Abs == 4 1 rows: Monaco Grand Prix
step	func	Count/Sum 1 rows: 2008 2 24
step	func	Upper(Lower) 2 rows: MONACO GRAND PRIX, BRAZILIAN GRAND PRIX
step	func	Case then F 2 rows: Monaco Grand Prix 6, Brazilian Grand Prix 0
step	subquery	circuitid__@in query 1 rows: Monaco Grand Prix
step	subquery	Exists OuterRef 1 rows: Brazilian Grand Prix
step	subquery	NotExists OuterRef 1 rows: Monaco Grand Prix
step	subquery	Subquery OuterRef column 2 rows: Monaco Grand Prix at Circuit de Monaco, Brazilian Grand Prix at Autódromo José Carlos Pace
step	subquery	circuitid == Subquery 1 rows: Brazilian Grand Prix
step	subquery	round == Subquery OuterRef 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	join	order_by path 2 rows: Brazilian Grand Prix at Autódromo José Carlos Pace, Monaco Grand Prix at Circuit de Monaco
step	join	order_by -alias 2 rows: Monaco Grand Prix at Circuit de Monaco, Brazilian Grand Prix at Autódromo José Carlos Pace
step	join	CTE column 2 rows: Monaco Grand Prix 1, Brazilian Grand Prix 1
step	join	CTE filter 1 rows: Brazilian Grand Prix 1
step	join	RowNumber partition 2 rows: Monaco Grand Prix 1, Brazilian Grand Prix 2
step	join	Rank order 2 rows: Brazilian Grand Prix 1, Monaco Grand Prix 2
step	cte	Subquery 2 rows: Monaco Grand Prix 2008, Brazilian Grand Prix 2008
step	cte	Exists 2 rows: Monaco Grand Prix false, Brazilian Grand Prix true
step	cte	RowNumber 2 rows: Monaco Grand Prix 1, Brazilian Grand Prix 2
step	cte	Case 2 rows: Monaco Grand Prix 0, Brazilian Grand Prix 1
step	cte	Cast 2 rows: Monaco Grand Prix 6, Brazilian Grand Prix 18
step	cte	F arithmetic 2 rows: Monaco Grand Prix 7, Brazilian Grand Prix 19
step	cte	Case over a list 2 rows: Monaco Grand Prix 0, Brazilian Grand Prix 1
step	hops	2 hops 1 rows: stop 1 in Monaco
step	hops	3 hops 1 rows: Renault from None
step	hops	reverse 2 rows: Autódromo José Carlos Pace 2008, Circuit de Monaco 2008
step	lookup_more	date__@yyyy_mm 1 rows: Monaco Grand Prix
step	lookup_more	round__@ne 1 rows: Brazilian Grand Prix
step	lookup_more	round__@nin 1 rows: Brazilian Grand Prix
step	lookup_more	Qor(Q) 1 rows: Monaco Grand Prix
step	qor_many	Qor of 40 literal arguments 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	qor_many	Qor by push! over 42 pairs 1 rows: Monaco Grand Prix
step	page	page(1) 1 rows: Brazilian Grand Prix
step	page	page(1, 1) 1 rows: Monaco Grand Prix
step	page	limit offset 1 rows: Monaco Grand Prix
step	aggregate	Count distinct/Max/Avg/Min 1 rows: 2008 2 18 12.0 6
step	aggregate	Sum(Case) 1 rows: 2008 1
step	aggregate	distinct 1 rows: 2008
step	aggregate	ToChar -alias 2 rows: Brazilian Grand Prix 2008-11, Monaco Grand Prix 2008-05
step	aggregate	CTE INNER 1 rows: Brazilian Grand Prix 1
step	engine_read	…                                (4 lines, each engine's own: see "The read shapes applications use most")
step	lookup_refusal	…                             (11 lines, each engine's own: see "The read shapes applications use most")
step	count	round__@gt 2; circuitid__country 1; year 1900 0
step	exists	year 2008 true; year 1900 false
step	lock	select_for_update(of = self) 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	raw_fetch	update +100: rounds 18, 106; in a transaction -100: rounds 6, 18
step	tables	columntable of list(T) name, round: Monaco Grand Prix, Brazilian Grand Prix; rounds 6, 18
step	write	ok
step	query	2 rows
step	row	1 2008 Monaco Grand Prix 2008-05-25
step	row	3 2009 Monaco Grand Prix 2009-05-24
step	update	1 rows; round 7
step	delete	1 rows; 1 left
step	bulk	2 rows; 2 read back
step	bulk_update	2 rows; rounds 7, 8
step	update_or_create	first created true; second created false; round 7
step	get_or_create	first created true; second created false; round 6; year::Int32, round::Int32, circuitid::Int64, token::String, name::String, created_at::ZonedDateTime, raceid::Int64, updated_on::Date, date::Date
step	cascade	3 rows; pitstop 2, race 1
step	cascade	0 pit stops left; 1 driver, debut none
step	cascade	seeded 1 pit stop, 1 driver; kept
step	transaction	committed 1 seen inside, 1 after; rolled back on TrimRollback, 0 left; removed 1
step	nested_transaction	committed 2 seen inside, 2 after; inner rolled back on TrimRollback, kept 2020; removed 3
step	spawned	@spawn 2 rows: Monaco Grand Prix, Brazilian Grand Prix; @async 2 rows: Monaco Grand Prix, Brazilian Grand Prix
step	fail	threw StatementError                  (the refused statement, `tools/failing.jl`)
step	close_all	1 open before, 0 after; the handle closed
```

The Postgres.jl variant prints its `shape` lines (`password, sslmode: 1 rows`, `no password: 1 rows`,
`no password, sslmode: 1 rows`) after `spawned`.

The untyped lines name each cell's type, which is the engine's own: MySQL and PostgreSQL read `year` and
`round` as `Int32` where SQLite reads `Int64`. The ids are a fresh database's with the binary run straight after `prep.jl`. `prep.jl` empties the tables
without resetting the server's sequence, and the JIT control's own write uses an id, so a binary run after the
JIT control (as the CI jobs run it) or a later run prints higher ones; the write reads Monaco's id first for the
same reason.

The pool hands the result to the typed read at the type the extension registers
(`backend_result_type`), and the read decodes it cell by cell over the cell types MySQL.jl delivers. With
no variables set it stops at the connect, as the JIT does.

## The Postgres.jl variant

`postgres/` is the MySQL variant's app on PostgreSQL through Postgres.jl, to measure the Postgres.jl
extension (`ext/PormGPostgresExt.jl`). Its entry, `postgres/main.jl`, boots through
`register_connection("f1", "postgresql://…"; adapter = "PostgreSQL", postgres_driver = "Postgres")`
and runs the typed read and the same single-row write. It reads the same `PORMG_TRIM_*` variables as the MySQL variant (the
table above), with the same port-1 default, where the read raises `PoolConnectError`. Its
`postgres/prep.jl` seeds the same way and refuses the same databases. From the repository root:

```
julia --project=test/trim/postgres -e 'using Pkg; Pkg.instantiate()'
julia --project=test/trim/postgres test/trim/postgres/main.jl  # the JIT control

mkdir -p build-postgres && cd build-postgres
JULIA_CPU_TARGET=native juliac --project ../test/trim/postgres --output-exe main \
  --trim=unsafe-warn --experimental ../test/trim/postgres/main.jl 2>&1 | tee build.log
./main
```

Against a server, with the variables exported, from the repository root:

```
julia --project=test/trim/postgres test/trim/postgres/prep.jl
julia --project=test/trim/postgres test/trim/postgres/main.jl  # boot ok, the row, the write
build-postgres/main
```

Against a server the trimmed binary connects, authenticates, registers its result types, binds the
parameters, runs the statement and returns the row its JIT control prints, as the MySQL variant does (with
`server	127.0.0.1:5432/pormg_trim`).

**Connection shapes (#1599 layer 2).** The fixture's own connection has a password and no `sslmode`. The
`shape` step (`postgres/main.jl`) opens the other three of `_dial`'s typed arms, each as a pool of its own
under its own key, reads the Monaco race through it (`db(key)`) and closes it: a password with
`sslmode=disable`, and no password with `sslmode=disable` or none. The two without a password log in as the
role `PORMG_TRIM_TRUST_USER` names, which the server must trust on the fixture's database and which needs
`SELECT` on its tables; the CI job creates `trim_trust`, adds its `trust` line to `pg_hba.conf` and grants it
after `prep.jl`. It also opens a password with
`read_timeout`, with and without `sslmode=disable`. With the variable unset the step prints `no password: skipped` and the job fails on it, so a
skipped shape never reads as run. Locally, as the database's superuser:

```
CREATE ROLE trim_trust LOGIN;                                    -- once
GRANT SELECT ON ALL TABLES IN SCHEMA public TO trim_trust;       -- in pormg_trim, after prep.jl made them
-- pg_hba.conf, before the other host lines, then reload:
-- host  pormg_trim  trim_trust  127.0.0.1/32  trust
```

then pass `PORMG_TRIM_TRUST_USER=trim_trust` through the runner's environment. With `PGPASSWORD` or `PGSSLMODE`
exported (even empty), the `shape` step refuses to run and the binary exits 23: Postgres.jl would fill the
missing password or `sslmode` from it, and the shapes would not be the ones named. With no variables set it stops at the connect, as the JIT does. The trimmed connect covers a connection string with a host, port, user, database, a password or
none, an `sslmode` or none and a `read_timeout` or none (PormG adds `options` itself). Any other connection parameter
(`connect_timeout`, `application_name`, `sslrootcert`, `sslcert`, `sslkey`, `statement_timeout`, …) takes
Postgres.jl's own connect, which a trimmed binary has no code for: it fails at the connect with
`PoolConnectError`, its cause a `MethodError`.

**Authentication roots.** SCRAM-SHA-256, PostgreSQL's default password authentication, runs in SASLAuth
through Base64's encode and decode pipes, which keep their stream in a field typed `IO`. A trimmed image
had no code for the `IOBuffer` methods those calls reach and failed with `MissingCodeError` while
authenticating. The Postgres.jl extension names them (`PormG.backend_trim_roots`), and
`PormG.trim_entrypoints(PostgresConnectionPool{:postgres})` at `postgres/main.jl`'s top level roots them
with `Base.Experimental.entrypoint`, which does nothing under the JIT (a `precompile` statement does not
keep code in a trimmed image). The cause is upstream: the roots stay until Base64's pipes are typed.

## The error path

A statement that fails on the server must reach the caller as its own error. In a trimmed image the error
path itself used to fail first: a cause walk's `hasproperty` or a lock check's `string` on an untyped
exception has no compiled code there, and the `MethodError` it raised replaced the server's error (#1599).
`tools/failing.jl` runs `SELECT raceid FROM pormg_trim_missing`, against a table no fixture creates, and
prints what the caller catches: the error's type, and for a `DatabaseError` its SQLSTATE, message and
cause type. The server variants run it after their read, their write and the timing, as the `fail` step (exit code 6
unless it raises the server's error: a `DatabaseError` whose cause is not a `MethodError`); on SQLite it is an entry of its own, `fail.jl`, so the read-only binary the workflow
checks is unchanged. Each binary prints what its JIT control prints:

```
step	fail	threw StatementError        # SQLite: build/fail <run dir>
  sqlstate: -
  message: no such table: pormg_trim_missing
  cause: SQLiteException
step	fail	threw StatementError        # MySQL 8.4
  sqlstate: 42S02
  message: Table 'pormg_trim.pormg_trim_missing' doesn't exist
  cause: StmtError
step	fail	threw StatementError        # PostgreSQL through Postgres.jl
  sqlstate: 42P01
  message: relation "pormg_trim_missing" does not exist
  cause: Error
```

Build `fail.jl` like `read.jl` (`--output-exe fail … ../test/trim/fail.jl`) and run it with a run directory;
it needs no seeding. The server variants print the step against a server; at the port-1 default they stop
at the read's connect first.

## The server variants' CI jobs

The `Trim (juliac)` workflow has two more jobs, one per server variant, each against a service container
it starts for the run (#1614):

- **`Trimmed read (MySQL 8.4)`** builds `mysql/main.jl` and runs it against `mysql:8.4`.
- **`Trimmed read (PostgreSQL 19, Postgres.jl)`** builds `postgres/main.jl` and runs it against
  `postgres:19`, whose default authentication over TCP is SCRAM-SHA-256: the job checks first that its
  own connection authenticated that way (`system_user`) and that the role's password is stored as a
  SCRAM verifier, so the Base64 roots `trim_entrypoints` adds for Postgres.jl are exercised.

Each job sets the `PORMG_TRIM_*` variables to its container, seeds `pormg_trim` with the variant's
`prep.jl`, runs the JIT control, builds the binary with the pinned Julia and JuliaC, and runs it under
`timeout -k 10 300`. Before the MySQL run the job flushes the server's privileges, which empties
`caching_sha2_password`'s cache: `prep.jl` and the JIT control logged in already, and without the flush the
binary would take the fast path and never run the full authentication a fresh server asks for. It fails unless the binary exits 0, prints the `row` line and the read-step lines, prints the write's
`write ok`, `query 2 rows`, `update 1 rows; round 7`, `delete 1 rows; 1 left` and `bulk 2 rows; 2 read back` lines (the written row's id is
not checked: the JIT control used one), and its `fail` step prints
`threw StatementError` with the server's own SQLSTATE (`42S02` on MySQL, `42P01` on PostgreSQL), the
server's message and a cause that is not a `MethodError`. The rows are reported as in the SQLite job, in
the job summary and the `trim-mysql` and `trim-postgres` artifacts, never checked. The passwords in the
workflow are throwaway values for those containers, which the run discards; they belong to no other server.

Besides the fixture and the workflow file, a pull request that changes `ext/PormGMySQLExt.jl`,
`ext/PormGPostgresExt.jl` or `ext/PormGSQLiteExt.jl` runs the workflow, since only its jobs compile
them in a trimmed build. A change under `src/` does
not, as for the SQLite job. Neither variant commits a `Manifest.toml`, so each run resolves the newest
MySQL.jl or Postgres.jl that PormG's `[compat]` admits: as for SQLite, a red nightly with no PormG change
may be a driver release, and the `Instantiate the fixture` step prints the versions.

## Running the server variants locally

`tools/runner.jl` runs a command with the `PORMG_TRIM_*` variables pointed at a local server, taking the
server's host, port, user and password from an integration configuration folder: `test/integration/db_my`
for MySQL, `test/integration/db_2` for PostgreSQL. It loads the folder in place with
`PormG.Configuration.load` (environment `dev`, as the integration suite does; `--env=` picks another), so
the folder's `connection.yml` is read by PormG and never copied, and it sets the variables in the child
process's environment only. The database is `pormg_trim` (`--database=` names another; it must contain
`trim`), which the integration account must be able to use: the fixture's database, never the suite's. It
prints `runner	<host>:<port>/<database>` and the child's exit code, never the user or the password, and
exits with the child's code. It runs in the integration environment, which carries both drivers:

```
julia --project=test/integration test/trim/tools/runner.jl db_my -- <command...>
```

`db_my` and `db_2` name this checkout's folders. The `connection.yml` files are gitignored, so in a git
worktree pass the main checkout's folder as a path instead
(`…/PormG.jl/test/integration/db_my`).

The folder must set `host:` (a name or an IPv4 address: the runner connects over TCP, as the fixture's URL
does) and `password:`, or the runner refuses it. It exits with the child's code, `128 + n` when signal `n`
killed the child, and 127 when the command could not be started.

The MySQL variant, from the repository root, after building `build-mysql/main` as above:

```
trim_my() { julia --project=test/integration test/trim/tools/runner.jl db_my -- "$@"; }
trim_my julia --project=test/trim/mysql test/trim/mysql/prep.jl   # PormG's DDL and the two races
trim_my julia --project=test/trim/mysql test/trim/mysql/main.jl   # the JIT control
trim_my julia --project=test/trim/mysql test/trim/mysql/prep.jl   # the two races again
sudo mysql -e "FLUSH PRIVILEGES"                                 # empty caching_sha2_password's cache, as CI does
trim_my build-mysql/main                                         # the trimmed binary
```

`prep.jl` and the JIT control log in, which fills `caching_sha2_password`'s cache, so without the flush the
binary takes the cached fast path and never runs the full authentication CI's job checks. The flush needs the
`RELOAD` privilege; an account without it still runs every step, on the fast path.

The PostgreSQL variant, after building `build-postgres/main`:

```
trim_pg() { julia --project=test/integration test/trim/tools/runner.jl db_2 -- "$@"; }
trim_pg julia --project=test/trim/postgres test/trim/postgres/prep.jl
trim_pg julia --project=test/trim/postgres test/trim/postgres/main.jl
trim_pg julia --project=test/trim/postgres test/trim/postgres/prep.jl
trim_pg build-postgres/main
```

Each binary run starts from `prep.jl`'s two races, as the JIT control does, so the binary prints the JIT
control's lines. Only the written rows' ids differ: `prep.jl` does not reset the server's sequences (see the
MySQL variant).

## Reading the build log

Two scripts in `tools/` count the verifier's rows in a `build.log` saved through `tee`. They need only
Python 3; run them with `-I`, as in the commands below. They are what the round comments on #1599
report:

```
python3 -I test/trim/tools/rows.py build/build.log          # totals, checked against the summary line
python3 -I test/trim/tools/classify.py build/build.log --layers
```

- **`rows.py`** splits the log into rows and prints the totals. The verifier prints its warnings as
  `Error #N` too, on their own counter, so the script tells them apart by counter and checks the
  result against the `Trim verify finished` line. It also counts the rows whose innermost PormG frame is
  in the query builder, the rows naming an abstract node type, and the scope-helper rows.
- **`classify.py`** puts each row into one class, A to I, first match wins: the remaining-work map of
  #1599 rounds 9 and 10. With `--layers` it also prints the rows by the track's layers (the table in
  #1599's body), in two views:
  - *where the row sits*: the innermost PormG file;
  - *by cause*: the layer that owns the class's fix.

  The two views disagree on purpose: a read of an abstract layer-4 slot sits in layer-5 code. The rules
  and the file → layer table are in the script's docstring. Change them in a PR of their own, so that
  one round's counts stay comparable with the next.
