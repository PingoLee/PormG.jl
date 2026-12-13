"""
A `DateTimeField` string takes Django's `parse_datetime` grammar on every engine, and SQLite reads its stored text by
a fixed-width subset of it (#1927).

The integration twin of `test/unit/test_timestamp_parser.jl`, on `Django_contract_scratch.event_time` (a
`DateTimeField(null=true)`, the table that mirrors Django's column types). It writes rows labelled `dt1927-…` and
removes them.

Before #1927 a timestamp string was accepted by TimeZones' parse (for a text ending in `Z` or `±hh:mm`) or by Julia's
`DateTime(s)` (for the rest), so `2026-1-5 9:30+0300`, a comma fraction or a space before the offset were refused,
while `2009` or `12009-05-24T14:00:00.000Z` were accepted. On SQLite the read took every text TimeZones' parse takes,
including an impossible offset (`+25:00`), read as a shifted instant.

Run:
  julia -t auto --project=test/integration test/integration/test_datetime_grammar_1927.jl
  PORMG_POSTGRES_DRIVER=Postgres julia -t auto --project=test/integration test/integration/test_datetime_grammar_1927.jl
  PORMG_DB=db_sl julia -t 1 --project=test/integration test/integration/test_datetime_grammar_1927.jl
  PORMG_DB=db_my julia -t auto --project=test/integration test/integration/test_datetime_grammar_1927.jl
"""

if !isdefined(Main, :PormG)
    include("common_setup.jl")
end
using Dates

const _DT1927_PREFIX = "dt1927-"

function _dt1927_cleanup!()
    q = M.Django_contract_scratch.objects
    q.filter("label__@startswith" => _DT1927_PREFIX)
    q.exists() && q.delete()
    return nothing
end

# The UTC instant a read value names: every engine reads a `DateTimeField` as a `ZonedDateTime`.
_dt1927_utc(v) = v isa PormG.Models.ZonedDateTime ? v.utc_datetime : v

# The value read back for one label.
_dt1927_read(label) = only(M.Django_contract_scratch.objects.filter("label" => label).values("event_time").list())[:event_time]

@testset "A DateTimeField string takes Django's parse_datetime grammar on $(adapter_name) (#1927)" begin
    _dt1927_cleanup!()
    try
        # What: `create`, `update` and `bulk_insert` with timestamp strings in Django's spellings that the write refused
        #   before #1927: one-digit fields, a `±hhmm` and a `±hh` offset, a comma fraction, whitespace before the
        #   offset, no seconds; then each row read back.
        # Expected: each row reads back as the UTC instant the string names (Django's offset arithmetic).
        # Why: the write's grammar is Django's `parse_datetime` regex, on every engine: a string Django accepts is
        #   stored as the instant Django would store.
        @testset "Django's spellings are written as their instants" begin
            cases = [
                ("2026-1-5 9:30+0300", DateTime(2026, 1, 5, 6, 30)),
                ("2026-03-13T12:00:00,5Z", DateTime(2026, 3, 13, 12, 0, 0, 500)),
                ("2026-03-13 12:00:00.123456 +01:00", DateTime(2026, 3, 13, 11, 0, 0, 123)),
                ("2026-03-13T09:00Z", DateTime(2026, 3, 13, 9)),
                ("2026-03-13 12:00:00-03", DateTime(2026, 3, 13, 15)),
            ]
            for (k, (text, want)) in enumerate(cases)
                M.Django_contract_scratch.objects.create("label" => "$(_DT1927_PREFIX)c$(k)", "event_time" => text)
                @test (text, _dt1927_utc(_dt1927_read("$(_DT1927_PREFIX)c$(k)"))) == (text, want)
            end
            q = M.Django_contract_scratch.objects
            q.filter("label" => "$(_DT1927_PREFIX)c1")
            q.update("event_time" => "2026-3-13 9:0+0130")
            @test _dt1927_utc(_dt1927_read("$(_DT1927_PREFIX)c1")) == DateTime(2026, 3, 13, 7, 30)
            bulk_insert(M.Django_contract_scratch.objects,
                        [(label = "$(_DT1927_PREFIX)b1", event_time = "2026-1-5T9:30:00,25-0330")])
            @test _dt1927_utc(_dt1927_read("$(_DT1927_PREFIX)b1")) == DateTime(2026, 1, 5, 13, 0, 0, 250)
        end

        # What: filters on `event_time` with two spellings of one instant, one canonical and one in Django's grammar.
        # Expected: the same row, by `=` and by `@range`.
        # Why: a filter value takes the write's grammar and is canonicalized the same way (#79), so SQLite's text
        #   comparison and PostgreSQL's and MySQL's instant comparison agree on any spelling.
        @testset "a filter value in Django's grammar matches the row" begin
            ids(spec...) = Set(r[:label] for r in M.Django_contract_scratch.objects.filter(
                "label__@startswith" => _DT1927_PREFIX, spec...).values("label").list())
            @test ids("event_time" => "2026-03-13T15:00:00.000+00:00") == Set(["$(_DT1927_PREFIX)c5"])
            @test ids("event_time" => "2026-3-13 12:00-0300") == Set(["$(_DT1927_PREFIX)c5"])
            @test ids("event_time__@range" => ("2026-3-13 14:59Z", "2026-03-13 15:01+00")) == Set(["$(_DT1927_PREFIX)c5"])
        end

        # What: a write and a filter with texts outside the grammar: a truncated text, a five-digit year, an offset out
        #   of range.
        # Expected: `InvalidValueError`, before any SQL.
        # Why: `2026-01-05T14` and `12009-…` were accepted before #1927 (the second written as year 2009); Django's
        #   grammar refuses both, and #79 refuses an offset past ±23:59.
        @testset "a text outside the grammar is refused" begin
            @test_throws PormG.InvalidValueError M.Django_contract_scratch.objects.create(
                "label" => "$(_DT1927_PREFIX)bad", "event_time" => "2026-01-05T14")
            @test_throws PormG.InvalidValueError M.Django_contract_scratch.objects.filter(
                "event_time" => "12009-05-24T14:00:00.000Z").count()
            @test_throws PormG.InvalidValueError M.Django_contract_scratch.objects.filter(
                "event_time" => "2026-03-13T12:00:00+2500").count()
            @test !M.Django_contract_scratch.objects.filter("label" => "$(_DT1927_PREFIX)bad").exists()
        end

        # What (SQLite only, where a timestamp is stored as text): texts written by raw SQL, as another writer would:
        #   Django's own naive text (`YYYY-MM-DD HH:MM:SS.ffffff`), a `±hhmm` offset with no fraction, and an
        #   impossible offset.
        # Expected: Django's text reads as the naive `DateTime` (microseconds truncated), the offset text as its
        #   instant, and the impossible offset as the stored text itself.
        # Why: #1927 option (a). The read takes a fixed-width grammar and fails open; before, `+25:00` read as an
        #   instant shifted by 25 hours, and a text with a `±hhmm` offset and no fraction read as the stored text.
        #   Raw SQL because the feature is about text PormG did not write.
        if only_on(:sqlite, "SQLite stores a timestamp as text; the other engines store a native timestamp")
            pool = PormG.config[PORMG_DB_FOLDER].connections
            @testset "SQLite reads Django's stored text, and hands back a text outside its grammar" begin
                for (k, stored) in enumerate(("2026-03-13 12:00:00.123456", "2026-03-13 12:00:00+0130",
                                              "2026-03-13T12:00:00.000+25:00"))
                    M.Django_contract_scratch.objects.create("label" => "$(_DT1927_PREFIX)raw$(k)")
                    PormG.ConnectionPool.fetch(pool, "UPDATE contract_django_scratch SET event_time = '$(stored)' " *
                                                     "WHERE label = '$(_DT1927_PREFIX)raw$(k)'")
                end
                @test _dt1927_read("$(_DT1927_PREFIX)raw1") == DateTime(2026, 3, 13, 12, 0, 0, 123)
                @test _dt1927_utc(_dt1927_read("$(_DT1927_PREFIX)raw2")) == DateTime(2026, 3, 13, 10, 30)
                @test _dt1927_read("$(_DT1927_PREFIX)raw3") == "2026-03-13T12:00:00.000+25:00"
            end
        end
    finally
        _dt1927_cleanup!()
    end
end
