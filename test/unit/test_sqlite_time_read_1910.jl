"""
SQLite reads back every time a write can store (#1910).

On SQLite a `TimeField` is text. Since #1904 a write stores `string(::Time)`, which carries up to nine
fraction digits, and the reader `Dialect._parse_sqlite_time` called `Time(::String)`, which reads at most
three: a `Time(9, 30, 0, 123, 456)` written by PormG came back as the `String` `"09:30:00.123456"`, and a
typed read (`list(T)` with a `Time` field) could not build the row. The reader now reads the text with the
write's own field parser (`Models._time_of_text`), so the write and the read share one rule, and anything
else still comes back as it is (fail-open).

What is pinned here:
  - the reader on each spelling a write stores (no fraction, milliseconds, microseconds, nanoseconds) and on
    the older spellings a pre-#1904 write left (`"9:30"`), directly and through `read_parser`;
  - fail-open: a value out of range, a string that is not a time, non-ASCII digits, a non-string;
  - the formatter's refusals keep their two messages after the parser was split out of it;
  - a real round trip on a temp SQLite database: `create` stores the nine-digit text, and `list()`,
    `list(T)` and a filter on the same value read it back as the `Time` that was written.
PostgreSQL and MySQL read a time through their drivers (`_parse_mysql_time` for MySQL's text); neither path
is touched, and their tests are unchanged.
"""
# julia --project=test/integration test/unit/test_sqlite_time_read_1910.jl

using Test
using Dates
using PormG
using PormG.Models: Model, IDField, TimeField
import PormG.ConnectionPool: fetch, SQLiteConnectionPool
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

struct Str1910MockSl <: PormG.PormGSQLite end
PormG.backend_sqlite_version(::Str1910MockSl) = 3045000

const _STR_D = PormG.Dialect

# ─────────────────────────────────────────────────────────────────────────────
# The SQLite time reader reads every fraction a write stores, and the older spellings
# Expected: `_parse_sqlite_time(string(t)) == t` for a `Time` with no fraction, milliseconds, microseconds and
# nanoseconds; `"9:30"` and `"09:30:00.5"` read as the time they spell; the same through `read_parser(CTime(),
# SQLite)`, the path a query's read takes. Why: before #1910 the microsecond and nanosecond texts, which
# `format_time_sql` writes since #1904, came back as `String`s.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the SQLite time reader reads every fraction a write stores (#1910)" begin
  parser = PormG.read_parser(PormG.CTime(), Str1910MockSl())
  for t in (Time(9, 30), Time(9, 30, 0, 123), Time(9, 30, 0, 123, 456), Time(9, 30, 0, 123, 456, 789),
            Time(0, 0, 0, 0, 0, 1), Time(23, 59, 59, 999, 999, 999))
    text = string(t)
    # The text is what a write stores: the formatter's own output.
    @test PormG.Models.format_time_sql(t) == text
    @test (text, _STR_D._parse_sqlite_time(text)) == (text, t)
    @test (text, parser(text)) == (text, t)
  end
  # The microsecond and nanosecond texts, spelled out: these are the #1910 cases.
  @test _STR_D._parse_sqlite_time("09:30:00.123456") === Time(9, 30, 0, 123, 456)
  @test _STR_D._parse_sqlite_time("09:30:00.123456789") === Time(9, 30, 0, 123, 456, 789)
  # A `SubString` reads the same as its `String`.
  @test _STR_D._parse_sqlite_time(SubString("x09:30:00.123456", 2)) === Time(9, 30, 0, 123, 456)
  # Spellings a pre-#1904 string write left in the column.
  @test _STR_D._parse_sqlite_time("9:30") === Time(9, 30)
  @test _STR_D._parse_sqlite_time("09:30:00.5") === Time(9, 30, 0, 500)
end

# ─────────────────────────────────────────────────────────────────────────────
# The reader stays fail-open
# Expected: a value out of range (`"25:99"`, `"24:00"`), a string that is not a time, ten fraction digits,
# non-ASCII digits, and a non-string value come back unchanged, directly and through `read_parser`. Why: a
# reader never raises on stored data it cannot read; the row still loads and shows what is there.
# ─────────────────────────────────────────────────────────────────────────────
@testset "the SQLite time reader returns what it cannot read unchanged (#1910)" begin
  parser = PormG.read_parser(PormG.CTime(), Str1910MockSl())
  # A final newline (`"09:30\n"`) is text too: `$` would match before it, so `_TIME_TEXT` ends at `\z`.
  for v in ("25:99", "24:00", "09:61", "not a time", "09:30:00.1234567890", "٠٩:٣٠:٠٠", "", "09:30\n",
            "09:30:00\n", " 09:30", 930, 9.5)
    @test (v, _STR_D._parse_sqlite_time(v)) === (v, v)
    @test (v, parser(v)) === (v, v)
  end
end

# ─────────────────────────────────────────────────────────────────────────────
# The formatter keeps its two refusals after its parser was split out
# Expected: `format_time_sql` refuses a string that is not a time of day with "invalid time format; …" and an
# out-of-range one with "invalid time of day; …", as #1904 shipped them. Why: the field parser moved into
# `_time_of_text` so the reader could share it; the write's messages must not move with it.
# ─────────────────────────────────────────────────────────────────────────────
@testset "format_time_sql keeps its refusals (#1910)" begin
  msg(v) = try; PormG.Models.format_time_sql(v); ""; catch e; e isa PormG.InvalidValueError ? sprint(showerror, e) : "other: $(typeof(e))"; end
  # #1966: the refusal states the grammar `_time_of_text` reads (it said "HH:MM, HH:MM:SS or HH:MM:SS.fffffffff").
  @test occursin("invalid time format; expected a time of day as h:m[:s[.f]]: hours, minutes and seconds of one or " *
                 "two digits, the seconds optional, and up to nine fraction digits", msg("not a time"))
  @test occursin("invalid time of day; hours run 0-23 and minutes and seconds 0-59", msg("25:99"))
  @test occursin("invalid time of day", msg("24:00"))
  # A final newline is no time of day for the write either, as it was not before #1904 (`Time(::String)`).
  @test occursin("invalid time format", msg("09:30\n"))
  @test PormG.Models._time_of_text("09:30:00.123456") === Time(9, 30, 0, 123, 456)
  @test PormG.Models._time_of_text("x") === :format
  @test PormG.Models._time_of_text("25:00") === :range
end

# ─────────────────────────────────────────────────────────────────────────────
# A real SQLite round trip of sub-millisecond times
# Expected: `create` stores `"09:30:00.123456"` and `"09:30:00.123456789"` (read raw), and `list()`, `list(T)`
# with a `Time` field, and a filter on the same `Time` return the `Time`s that were written. Why: this is the
# issue's "done when": before #1910 `list()` returned the text and `list(T)` could not build the row.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a sub-millisecond time round-trips on SQLite through list() and list(T) (#1910)" begin
  mktempdir() do dir
    pool = SQLiteConnectionPool(joinpath(dir, "str1910.sqlite"); pool_size = 1)
    key = "str1910_sqlite"
    PormG.config[key] = PormG.Configuration.Settings(connections = pool, db_def_folder = dir, change_data = true)
    try
      fetch(pool, "CREATE TABLE str1910_pit_stop (id INTEGER PRIMARY KEY AUTOINCREMENT, time TEXT NOT NULL);")
      model = Model("str1910_pit_stop", id = IDField(), time = TimeField())
      model.connect_key = key
      written = [Time(9, 30, 0, 123, 456), Time(9, 30, 0, 123, 456, 789), Time(14, 5, 7)]
      for t in written
        model.objects.create("time" => t)
      end
      # What the column holds: the formatter's text, nine digits included.
      stored = [r[:time] for r in PormG.Dialect.Tables.rowtable(fetch(pool, "SELECT time FROM str1910_pit_stop ORDER BY id;"))]
      @test stored == ["09:30:00.123456", "09:30:00.123456789", "14:05:07"]

      rows = model.objects.order_by("id").values("id", "time").list()
      @test [r[:time] for r in rows] == written
      @test all(r -> r[:time] isa Time, rows)

      Row = NamedTuple{(:id, :time), Tuple{Int64, Time}}
      typed = model.objects.order_by("id").list(Row)
      @test typed isa Vector{Row}
      @test [r.time for r in typed] == written

      # A filter binds the same text a write stores, so it finds the row, which reads back as the `Time`.
      hit = model.objects.filter("time" => Time(9, 30, 0, 123, 456, 789)).list(Row)
      @test length(hit) == 1 && hit[1].time === Time(9, 30, 0, 123, 456, 789)
    finally
      delete!(PormG.config, key)
      PormG.ConnectionPool.close_pool!(pool)
    end
  end
end
