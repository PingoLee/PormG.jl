# ============================================================
# test/unit/test_one_text_reader_1966.jl — one text reading per value kind: the four places #1954–#1956 left (#1966)
#
# After #1955, #1954 and #1956 a decimal, a date, a time and a boolean each have one text reader that `default=`, the
# catalog and array elements share. Four places still read or described that text on their own:
#   1. `bulk_insert(…; returning)` matched a numeric key through `parse(Decimals.Decimal, …)`;
#   2. `__@yyyy_mm` took a two-digit month only;
#   3. a refused time text was told "HH:MM, HH:MM:SS or HH:MM:SS.fffffffff", which `"9:5"` contradicts;
#   4. SQLite's boolean reader returns a stored value other than 0/1 as it is (Django's behavior, kept).
# No live database except item 4, which writes a stored `'t'` into a temporary SQLite file.
# ============================================================

using Test
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))
using PormG
using PormG.Models: Model, IDField, DateField, DateTimeField, format_yyyy_mm

const QB1966 = PormG.QueryBuilder

# ─────────────────────────────────────────────────────────────────────────────
# 1. A returned numeric key is read by the decimal reader
# What it tests: `_bulk_returning_key_text(true, text)`, the text `bulk_insert(…; returning)` matches a returned key by:
#   `"1.23456789e6"` and `"1234567.89"` are one key; two keys that differ past the 20th fraction digit are two; an
#   integral text is its integer (`"042"` → `"42"`), a trailing zero is not a digit; a non-numeric text compares as
#   itself. A `Decimal` (the key PostgreSQL's driver returns) gives the text its spelling as text gives, every digit
#   kept. `_parsed_key_decimal` is gone.
# Why it matters: Decimals 0.4's `parse` refused the exponent (that key fell back to its text and met nothing) and cut a
#   fraction at 20 digits (two keys compared equal), and its `normalize` cut a returned `Decimal` the same way, so a
#   returned row was matched to the wrong sent row, or to none. The text assertions fail on the old code under
#   Decimals 0.4, the version LibPQ pins and the suite resolves; the `Decimal` ones fail on it under any version.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a returned numeric bulk key is read by the decimal reader (#1966)" begin
    key(t) = QB1966._bulk_returning_key_text(true, t)
    @test key("1.23456789e6") == key("1234567.89")
    @test key("0.12345678901234567890123") != key("0.12345678901234567890124")
    @test key("042") == "42" && key("42.0") == "42"
    @test key("1.50") == key("1.5")
    # Spellings Decimals 0.4's parser refused or kept apart: an upper-case exponent, a negative zero.
    @test key("1E3") == key("1000") && key("-0.0") == key("0")
    @test key("abc") == "abc"
    # The returned side: a decoded `Decimal` meets the sent text of the same value, and keeps every digit.
    dec(t) = PormG.Models._decimal_of_text(t)
    @test key(dec("0.12345678901234567890123")) == key("0.12345678901234567890123")
    @test key(dec("0.12345678901234567890123")) != key(dec("0.12345678901234567890124"))
    @test key(PormG.Models.Decimals.Decimal(0, 150, -2)) == key("1.5")
    @test key(PormG.Models.Decimals.Decimal(0, 420, -1)) == key("42")
    @test key(PormG.Models.Decimals.Decimal(1, 0, 0)) == key("0")
    @test !isdefined(QB1966, :_parsed_key_decimal)
end

# A mock PostgreSQL connection: the renders below are inspected, never run.
struct _MockPg1966 <: PormG.PormGPostgres end
const _Ev1966 = Model("events_1966", id = IDField(), happened = DateField(), logged_at = DateTimeField())
_Ev1966.connect_key = "t1966"
PormG.config["t1966"] = PormG.Configuration.Settings(connections = _MockPg1966(), change_data = true)

# ─────────────────────────────────────────────────────────────────────────────
# 2. `__@yyyy_mm` takes a one-digit month and binds the two-digit label
# What it tests: `format_yyyy_mm("2024-1")` is `"2024-01"`; a `DateField` filter on `"2024-1"` binds the same range as
#   `"2024-01"`; a `DateTimeField` filter and `@in` bind `"2024-01"`, the text `to_char(…, 'YYYY-MM')` prints. A month of
#   three digits, `0`, `00` or `13` is still refused.
# Why it matters: a date takes Django's `parse_date` grammar since #1954 (`"2024-1-5"` is a date), and the label was the
#   one date text that still required two month digits; where it is compared as text it must be the two-digit form.
# ─────────────────────────────────────────────────────────────────────────────
@testset "@yyyy_mm takes a one-digit month and binds the two-digit label (#1966)" begin
    @test format_yyyy_mm("2024-1") == "2024-01"
    @test format_yyyy_mm("2024-9") == "2024-09"
    @test format_yyyy_mm("2024-01") == "2024-01"
    @test format_yyyy_mm("2024-12") == "2024-12"
    for bad in ("2024-001", "2024-0", "2024-00", "2024-13", "2024-", "2024-1\n")
        @test_throws PormG.InvalidValueError format_yyyy_mm(bad)
    end
    params(f) = _Ev1966.objects.filter(f).list(show_query = :dict)[:parameters]
    @test params("happened__@yyyy_mm" => "2024-1") == ["2024-01-01", "2024-02-01"]
    @test params("happened__@yyyy_mm" => "2024-1") == params("happened__@yyyy_mm" => "2024-01")
    @test params("logged_at__@yyyy_mm" => "2024-1") == ["2024-01"]
    @test params("happened__@yyyy_mm__@in" => ["2024-1", "2024-02"]) == [["2024-01", "2024-02"]]
    # A pattern lookup matches the text as written (a prefix, not a month): it is not normalized.
    @test params("happened__@yyyy_mm__@startswith" => "2024-1") == ["2024-1%"]
end

# ─────────────────────────────────────────────────────────────────────────────
# 3. A refused time text is told the grammar the reader takes
# What it tests: `format_time_sql("not a time")` and `TimeField(default = "09:30:00.1234567891")` refuse with the grammar
#   `_time_of_text` reads: one or two digits per part, the seconds optional, up to nine fraction digits after `.` or `,`.
# Why it matters: the write said "HH:MM, HH:MM:SS or HH:MM:SS.fffffffff", which `"9:5"` (a time since #1954) contradicts,
#   and a default with ten fraction digits was told only that it was not a time.
# ─────────────────────────────────────────────────────────────────────────────
@testset "a refused time text states the grammar the reader takes (#1966)" begin
    msg(f) = try f(); "accepted" catch e; e isa PormG.PormGError || rethrow(); PormG.error_message(e) end
    grammar = "h:m[:s[.f]]: hours, minutes and seconds of one or two digits, the seconds optional, and up to nine " *
              "fraction digits after \".\" or \",\""
    write = msg(() -> PormG.Models.format_time_sql("not a time"))
    @test occursin("invalid time format; expected a time of day as " * grammar, write)
    @test !occursin("HH:MM", write)
    default = msg(() -> PormG.Models.TimeField(default = "09:30:00.1234567891"))
    @test occursin("it is not a time in the form " * grammar, default)
    # The grammar it states is the one it reads.
    @test PormG.Models.format_time_sql("9:5") == "09:05:00"
    @test PormG.Models.format_time_sql("09:30:00,123456789") == "09:30:00.123456789"
end

# ─────────────────────────────────────────────────────────────────────────────
# 4. SQLite's boolean reader keeps Django's behavior; a typed read refuses the row, naming the column
# What it tests: a SQLite `BooleanField` column holding `'t'` (written by another tool) reads as the `String` `"t"` in an
#   untyped read, as Django's `convert_booleanfield_value` returns it, and a typed read into a `Bool` field refuses that
#   row with an `InvalidValueError` naming the field, never a bare `MethodError`.
# Why it matters: the decision (#1966) keeps the reader as Django's; the typed read is where a `String` cannot go into a
#   `Bool`, and its refusal must say which column.
# ─────────────────────────────────────────────────────────────────────────────
module M1966
import PormG.Models
Lap::Models.ModelType = Models.Model(lapid = Models.IDField(), pitted = Models.BooleanField(null = true),
                                     lap = Models.IntegerField())
Models.@models Lap
end
struct LapRow1966
    lapid::Int64
    pitted::Union{Bool, Nothing}
    lap::Int64
end

@testset "a stored 't' reads as text untyped and is refused typed, naming the column (#1966)" begin
    dir = mktempdir()
    PormG.Configuration.register_connection("t1966_sl", joinpath(dir, "laps.sqlite"); adapter = "SQLite",
                                            env = "prod", pool_size = 1, change_db = true, change_data = true)
    try
        PormG.Models.set_models(M1966.MODEL_SET; key = "t1966_sl")
        PormG.Migrations.ensure_table!(M1966.Lap, "t1966_sl")
        M1966.Lap.objects.create("pitted" => true, "lap" => 1)
        # Another tool's write: the text a PostgreSQL dump spells a boolean with. Raw SQL is the point here.
        PormG.ConnectionPool.fetch(PormG.config["t1966_sl"].connections,
                                   "INSERT INTO \"lap\" (\"pitted\", \"lap\") VALUES ('t', 2)")
        @test [r["pitted"] for r in M1966.Lap.objects.order_by("lap").list()] == Any[true, "t"]
        err = try
            M1966.Lap.objects.order_by("lap").list(LapRow1966); nothing
        catch e
            e
        end
        @test err isa PormG.InvalidValueError
        @test occursin("field `pitted`", PormG.error_message(err))
        @test occursin("row 2", PormG.error_message(err))
    finally
        PormG.ConnectionPool.close_pool!(PormG.config["t1966_sl"].connections)
        delete!(PormG.config, "t1966_sl")
    end
end

# The mock key the renders above used; the files after this one never see it.
delete!(PormG.config, "t1966")
