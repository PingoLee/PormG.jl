# The oracle for the write grammar's new shapes (#1927): Django's `parse_datetime` regex and its offset
# arithmetic, with `parse_date`'s regex for a date alone. Not run by the test suite (no Python on CI);
# `django_parse_datetime_gen.jl` runs it (`python3 -I`) and records its answers in
# `django_parse_datetime_expected.jl`, which `test/unit/test_timestamp_parser.jl` reads.
#
# `datetime_re`, `date_re` and the body of the regex branch of `parse_datetime` / `parse_date` are copied from
# django/utils/dateparse.py, and `get_fixed_timezone` from django/utils/timezone.py (Django `main`, 2026-12-13).
# The `fromisoformat` attempt before the regex is left out: Django's regex is PormG's reference, not Python's
# ISO parser.
#
# Copyright (c) Django Software Foundation and individual contributors.
# All rights reserved.
#
# Redistribution and use in source and binary forms, with or without modification, are permitted provided
# that the following conditions are met:
#   1. Redistributions of source code must retain the above copyright notice, this list of conditions and
#      the following disclaimer.
#   2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and
#      the following disclaimer in the documentation and/or other materials provided with the distribution.
#   3. Neither the name of Django nor the names of its contributors may be used to endorse or promote
#      products derived from this software without specific prior written permission.
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED
# WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A
# PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE LIABLE FOR ANY
# DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
# PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
# HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
# NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
# POSSIBILITY OF SUCH DAMAGE.
#
# Input: JSON lines, one string each, on stdin. Output: one answer per input line, in order, on stdout:
# the UTC instant at millisecond precision (`yyyy-mm-ddTHH:MM:SS.sss`, a naive value read as UTC, the
# microseconds truncated), or `nomatch` (neither regex matches), or `invalid` (a regex matches and
# `datetime` refuses the fields, as Django raises `ValueError`).
import datetime
import json
import re
import sys
from datetime import timedelta, timezone

date_re = re.compile(r"(?P<year>\d{4})-(?P<month>\d{1,2})-(?P<day>\d{1,2})$")

datetime_re = re.compile(
    r"(?P<year>\d{4})-(?P<month>\d{1,2})-(?P<day>\d{1,2})"
    r"[T ](?P<hour>\d{1,2}):(?P<minute>\d{1,2})"
    r"(?::(?P<second>\d{1,2})(?:[.,](?P<microsecond>\d{1,6})\d{0,6})?)?"
    r"\s*(?P<tzinfo>Z|[+-]\d{2}(?::?\d{2})?)?$"
)


def get_fixed_timezone(offset):
    """Return a tzinfo instance with a fixed offset from UTC."""
    if isinstance(offset, timedelta):
        offset = offset.total_seconds() // 60
    sign = "-" if offset < 0 else "+"
    hhmm = "%02d%02d" % divmod(abs(offset), 60)
    name = sign + hhmm
    return timezone(timedelta(minutes=offset), name)


def parse_datetime(value):
    if match := datetime_re.match(value):
        kw = match.groupdict()
        kw["microsecond"] = kw["microsecond"] and kw["microsecond"].ljust(6, "0")
        tzinfo = kw.pop("tzinfo")
        if tzinfo == "Z":
            tzinfo = datetime.UTC
        elif tzinfo is not None:
            offset_mins = int(tzinfo[-2:]) if len(tzinfo) > 3 else 0
            offset = 60 * int(tzinfo[1:3]) + offset_mins
            if tzinfo[0] == "-":
                offset = -offset
            tzinfo = get_fixed_timezone(offset)
        kw = {k: int(v) for k, v in kw.items() if v is not None}
        return datetime.datetime(**kw, tzinfo=tzinfo)


def parse_date(value):
    if match := date_re.match(value):
        kw = {k: int(v) for k, v in match.groupdict().items()}
        return datetime.date(**kw)


def answer(text):
    try:
        dt = parse_datetime(text)
        if dt is None:
            d = parse_date(text)
            if d is None:
                return "nomatch"
            dt = datetime.datetime(d.year, d.month, d.day)
        if dt.tzinfo is not None:
            dt = dt.astimezone(datetime.UTC)
    except (ValueError, OverflowError):
        return "invalid"
    return "%04d-%02d-%02dT%02d:%02d:%02d.%03d" % (
        dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second, dt.microsecond // 1000)


for line in sys.stdin:
    text = json.loads(line)
    sys.stdout.write(answer(text) + "\n")
