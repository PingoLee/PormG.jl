"""
`DateField` and `TimeField` text follows Django's `parse_date` and `parse_time`, on every path (#1954).

A write and a filter read a date with `format_date_sql` (`yyyy-mm-dd` exactly) and a time with `_time_of_text`
(#1904, #1910), while `DateField(default=)`, `TimeField(default=)` and the migration reader of a catalog default
used Julia's `Date(::String)` and `Time(::String)`. The two disagreed both ways: a default took `"2024"`, `"2024-01"`,
`"-2024-01-01"`, `"9"` and `"009:30"`, which a write refuses, and refused a time with more than three fraction
digits, which a write stores (so a PostgreSQL `time(6)` default read back from the catalog with no default).

Now one parser per kind: `_date_of_text` (Django's `parse_date`: a four-digit year, a one- or two-digit month and
day) and `_time_of_text` (Django's `parse_time`: one- or two-digit hour, minute and second, `.` or `,` before the
fraction), with PormG's checks on top: ASCII digits, fields valid for `Date`/`Time`, a fraction of up to nine
digits kept as nanoseconds. The write, the filter, `default=`, the catalog reader, the SQLite reader and a date
array element all call them.
"""
# julia --project=test/integration test/unit/test_date_time_grammar_1954.jl

using Test
using Dates
using PormG
import PormG: Models, Dialect, Migrations, CDate, CTime, LiteralDefault
isdefined(Main, :SQLite) || include(joinpath(@__DIR__, "..", "load_drivers.jl"))

raised1954(thunk) = try thunk(); nothing catch e; e end

const DATES_ACCEPTED_1954 = ("2024-01-05" => Date(2024, 1, 5), "2024-1-5" => Date(2024, 1, 5),
                             "2024-12-31" => Date(2024, 12, 31), "2024-02-29" => Date(2024, 2, 29),
                             "0001-1-1" => Date(1, 1, 1))
const DATES_REFUSED_1954 = ("2024", "2024-01", "-2024-01-01", "02024-01-01", " 2024-01-05", "2024-01-05\n",
                            "2024-02-30", "2023-02-29", "2024-13-01", "2024-001-05", "2024/01/05", "24-01-05",
                            "\u0662\u0660\u0662\u0664-01-05", "2024-01-05T00:00:00", "")
const TIMES_ACCEPTED_1954 = ("09:30" => Time(9, 30), "9:30" => Time(9, 30), "9:5" => Time(9, 5),
                             "09:30:5" => Time(9, 30, 5), "09:30:00.123" => Time(9, 30, 0, 123),
                             "09:30:00,5" => Time(9, 30, 0, 500),
                             "09:30:00.123456" => Time(9, 30, 0, 123, 456),
                             "09:30:00.123456789" => Time(9, 30, 0, 123, 456, 789), "0:0" => Time(0))
const TIMES_REFUSED_1954 = ("9", "009:30", "09:300", "09:30:00.1234567891", " 09:30", "09:30\n", "24:00:00",
                            "09:60", "09:30:00.", "09:30:00;5", "\uff10\uff19:30", "\u0661\u0662:30", "")

# What: `format_date_sql` (a write's and a filter's) on each spelling.
# Expected: `yyyy-m-d` accepted and bound as `string(::Date)`; the rest refused with `InvalidValueError`, a calendar
#   error with "not a calendar date".
# Why: a write used `^[0-9]{4}-[0-9]{2}-[0-9]{2}$`; Django's `parse_date` also takes a one-digit month and day, as
#   `DateTimeField` already does (#1927). The bound text is the normalized date, so SQLite stores and compares one form.
@testset "a date write and filter take Django's parse_date grammar (#1954)" begin
  for (text, d) in DATES_ACCEPTED_1954
    @test Models.format_date_sql(text) == string(d)
  end
  for text in DATES_REFUSED_1954
    @test raised1954(() -> Models.format_date_sql(text)) isa PormG.InvalidValueError
  end
  @test occursin("not a calendar date", sprint(showerror, raised1954(() -> Models.format_date_sql("2024-02-30"))))
end

# What: `DateField(default=)` and `_coerce_default(…, CDate)` on the same spellings.
# Expected: the same `Date` the write reads; every text the write refuses is refused (`FieldValidationError`).
# Why: they used `Date(::String)`, which took `"2024"`, `"2024-01"`, `"-2024-01-01"` and `"02024-01-01"`.
@testset "a date default and a catalog date take the write's grammar (#1954)" begin
  for (text, d) in DATES_ACCEPTED_1954
    @test Models.DateField(default = text).default == d
    @test Migrations._coerce_default(text, CDate()) == d
  end
  for text in DATES_REFUSED_1954
    @test raised1954(() -> Models.DateField(default = text)) isa PormG.FieldValidationError
    @test raised1954(() -> Migrations._coerce_default(text, CDate())) isa PormG.FieldValidationError
  end
  @test Models.DateField(default = DateTime(2024, 1, 5, 10)).default == Date(2024, 1, 5)
end

# What: SQLite's reader of a stored date text and a date array element.
# Expected: a `yyyy-m-d` text reads as its `Date`; anything else comes back as it is (the reader is fail-open);
#   an array element is read by the same parser, still stripped of surrounding space.
# Why: one reading of a date's text, as `_parse_sqlite_time` shares the time one (#1910).
@testset "SQLite's date reader and a date array element share the parser (#1954)" begin
  @test Dialect._parse_sqlite_date("2024-1-5") == Date(2024, 1, 5)
  @test Dialect._parse_sqlite_date("2024-01-05") == Date(2024, 1, 5)
  for text in ("2024", "2024-02-30", "2024-01-05 00:00:00")
    @test Dialect._parse_sqlite_date(text) == text
  end
  @test Models.canonical_array_literal("{2024-1-5,2024-12-31}", CDate()) == "{2024-01-05,2024-12-31}"
  @test Models.canonical_array_literal("{ 2024-1-5 }", CDate()) == "{2024-01-05}"   # the literal trims, as before
  @test Models.ArrayField(Models.DateField(); default = ["2024-1-5"]).default == "{2024-01-05}"
  @test raised1954(() -> Models.canonical_array_literal("{2024-01}", CDate())) isa PormG.InvalidValueError
end

# What: `format_time_sql` (a write's and a filter's) on each spelling.
# Expected: Django's `parse_time` shapes accepted and bound as `string(::Time)`, nanoseconds kept; the rest refused.
# Why: the grammar took a two-digit minute and second only and `.` only; Django takes one digit and `,` too.
@testset "a time write and filter take Django's parse_time grammar, to nanoseconds (#1954)" begin
  for (text, t) in TIMES_ACCEPTED_1954
    @test Models.format_time_sql(text) == string(t)
  end
  for text in TIMES_REFUSED_1954
    @test raised1954(() -> Models.format_time_sql(text)) isa PormG.InvalidValueError
  end
end

# What: `TimeField(default=)` and `_coerce_default(…, CTime)` on the same spellings, and a microsecond default
#   against its catalog text.
# Expected: the same `Time` the write reads; the refusals refused; `Hour(5)` still 05:00; a `time(6)` column's
#   catalog text `09:30:00.123456` is the declared `Time(9, 30, 0, 123, 456)`, so the defaults compare equal.
# Why: `Time(::String)` took `"9"` and `"009:30"` and refused more than three fraction digits, so a microsecond
#   default could not be declared as text and the catalog's was warned about and dropped (re-planned each run).
@testset "a time default and a catalog time take the write's grammar (#1954)" begin
  for (text, t) in TIMES_ACCEPTED_1954
    @test Models.TimeField(default = text).default == t
    @test Migrations._coerce_default(text, CTime()) == t
  end
  for text in TIMES_REFUSED_1954
    @test raised1954(() -> Models.TimeField(default = text)) isa PormG.FieldValidationError
    @test raised1954(() -> Migrations._coerce_default(text, CTime())) isa PormG.FieldValidationError
  end
  @test Models.TimeField(default = Hour(5)).default == Time(5)
  @test raised1954(() -> Models.TimeField(default = 5)) isa PormG.FieldValidationError
  declared = Models.TimeField(default = Time(9, 30, 0, 123, 456)).default
  @test LiteralDefault(Migrations._coerce_default("09:30:00.123456", CTime())) == LiteralDefault(declared)
end

# What: `Model_to_str` on a model with a `DateField` and a microsecond `TimeField` default, as inspectdb writes one
#   read from the catalog.
# Expected: each default is written as its text in a string (`default="2024-01-05"`, `default="09:30:00.123456"`),
#   which the constructor reads back to the same value.
# Why: written bare, `default=2024-01-05` is a subtraction and `default=09:30:00.123456` a parse error; a microsecond
#   time default reaches inspectdb now that the catalog reader keeps it (#1954).
@testset "Model_to_str writes a date or time default as its text (#1954)" begin
  model = Models.Model("race_schedule_1954", raceid = Models.IDField(),
    race_day = Models.DateField(default = "2024-1-5"),
    lights_out = Models.TimeField(default = "09:30:00.123456"))
  src = Models.Model_to_str(model)
  @test occursin("default=\"2024-01-05\"", src)
  @test occursin("default=\"09:30:00.123456\"", src)
  @test Models.TimeField(default = "09:30:00.123456").default == Time(9, 30, 0, 123, 456)
end
