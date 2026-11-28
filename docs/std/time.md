# std/time

```rust
import "std/time";
```

Wall-clock and monotonic clocks, UTC calendar conversion, and ISO-8601 / HTTP date formatting and parsing. Calendar functions use the proleptic Gregorian calendar in UTC and work for any year, including before 1970. There are no time zones and no leap seconds.

```rust
var buf: [40]u8;
time_format_iso_ns(time_now(), 3, &buf[0]);
println(&buf[0]);                       // 2026-11-27T11:40:32.671Z

let start = time_monotonic_ns();
work();
println("took ", time_since_ns(start) / 1000000, " ms");
```

## Types

```rust
struct TimeSpec { sec: i64, nsec: i64 }

struct DateTime {
    year: i64,
    month: i64,    // 1..12
    day: i64,      // 1..31
    hour: i64, minute: i64, second: i64,
    nsec: i64,     // 0..999999999
    weekday: i64,  // 0 = Sunday .. 6 = Saturday
    yday: i64,     // 0..365
}
```

Constants: `TIME_NS_PER_SEC` (1000000000), `TIME_SECS_PER_DAY` (86400).

## Clocks

| Function | Meaning |
| --- | --- |
| `time_now() TimeSpec` | wall-clock time since 1970-01-01T00:00:00Z |
| `time_unix() i64` | the same in whole seconds |
| `time_monotonic_ns() i64` | nanoseconds on a clock that never goes backwards (arbitrary start) |
| `time_monotonic() TimeSpec` | the monotonic clock as seconds and nanoseconds |
| `time_since_ns(start: i64) i64` | nanoseconds since an earlier `time_monotonic_ns()` reading |
| `time_diff_ns(a: TimeSpec, b: TimeSpec) i64` | `a - b` in nanoseconds |

How each system provides them:

| | Linux | macOS |
| --- | --- | --- |
| wall clock | `clock_gettime(CLOCK_REALTIME)`, nanoseconds | `gettimeofday`, **microsecond** resolution (`nsec` is a multiple of 1000) |
| monotonic | `clock_gettime(CLOCK_MONOTONIC)` | `mach_absolute_time`, which the `gettimeofday` system call returns through its third argument, scaled by the `mach_timebase_info` trap (1/1 on Intel Macs) |

macOS has no `clock_gettime` system call (the C library computes it from the shared "commpage"). Like the C library's `mach_absolute_time`, the macOS monotonic clock stops while the machine sleeps; Linux `CLOCK_MONOTONIC` also excludes suspend.

## Calendar

| Function | Meaning |
| --- | --- |
| `time_to_date(secs: i64) DateTime` | break epoch seconds into a UTC date and time (`nsec` 0) |
| `time_to_date_ns(ts: TimeSpec) DateTime` | the same, keeping the nanoseconds |
| `time_from_date(year, month, day, hour, minute, second) i64` | epoch seconds for a UTC date and time; out-of-range time fields simply add up |
| `time_from_datetime(dt: *DateTime) i64` | the same from a `DateTime` (weekday and yday ignored) |
| `time_days_from_civil(year, month, day) i64` | days since 1970-01-01 (negative before) |
| `time_is_leap_year(year) bool` | Gregorian leap year |
| `time_days_in_month(year, month) i64` | 28..31, or 0 for an invalid month |
| `time_weekday_name(weekday) *u8` | `"Sun"` .. `"Sat"` |
| `time_month_name(month) *u8` | `"Jan"` .. `"Dec"` |

```rust
let dt = time_to_date(1234567890);
println(dt.year, "-", dt.month, "-", dt.day, " ", time_weekday_name(dt.weekday));   // 2009-2-13 Fri
println(time_from_date(2000, 2, 29, 0, 0, 0));                                     // 951782400
```

## Formatting

Each writes a NUL-terminated string into `buf` and returns its length.

| Function | Output | Room needed |
| --- | --- | --- |
| `time_format_iso(secs, buf) i64` | `2009-02-13T23:31:30Z` | 21 bytes |
| `time_format_iso_ns(ts: TimeSpec, digits, buf) i64` | `digits` (0..9) fractional digits: `2023-11-14T22:13:20.123Z` | 31 bytes |
| `time_format_datetime(dt: *DateTime, digits, buf) i64` | the same from a `DateTime` | 31 bytes |
| `time_format_http(secs, buf) i64` | `Fri, 13 Feb 2009 23:31:30 GMT` (RFC 7231) | 30 bytes |

Years have at least four digits; negative years get a leading `-`.

## Parsing

`time_parse_iso(s: *u8, out: *i64) bool` reads `YYYY-MM-DD`, `YYYY-MM-DDTHH:MM` or `YYYY-MM-DDTHH:MM:SS`, with an optional fraction (`.250`, ignored) and an optional zone: `Z`, `+hh:mm`, `-hh:mm`, `+hhmm`. A space may replace the `T`. Without a zone the time is taken as UTC. Stores epoch seconds and returns true if the whole string was valid (including the day of the month).

```rust
var t = 0;
if time_parse_iso("2026-11-27T10:05:00+01:00", &t) { println(t); }   // 1795770300
```
