// std/time - clocks, calendar dates and ISO-8601 / HTTP formatting.
//
// Wall clock: Linux clock_gettime(CLOCK_REALTIME), nanosecond resolution;
//             macOS gettimeofday, microsecond resolution (macOS has no
//             clock_gettime system call; the C library builds it from the
//             shared "commpage" and the timestamp counter).
// Monotonic:  Linux clock_gettime(CLOCK_MONOTONIC);
//             macOS mach_absolute_time, which the gettimeofday system call
//             hands back through its third argument, scaled by the
//             mach_timebase_info trap (1/1 on Intel Macs). Like the C
//             library's mach_absolute_time it does not advance while the
//             machine sleeps.
// Calendar conversions use the proleptic Gregorian calendar in UTC and work
// for any year, before 1970 too. No time zones and no leap seconds.

struct TimeSpec { sec: i64, nsec: i64 }

struct DateTime {
    year: i64,
    month: i64,    // 1..12
    day: i64,      // 1..31
    hour: i64,     // 0..23
    minute: i64,   // 0..59
    second: i64,   // 0..59
    nsec: i64,     // 0..999999999
    weekday: i64,  // 0 = Sunday .. 6 = Saturday
    yday: i64,     // 0..365, day of the year
}

// clock_gettime on Linux: x86-64, or the generic table on aarch64.
const TIME_SYS_CLOCK_GETTIME = 228 * (ARCH_X86_64 as i64) + 113 * (ARCH_AARCH64 as i64);
const TIME_NS_PER_SEC = 1000000000;
const TIME_SECS_PER_DAY = 86400;

// ---------------------------------------------------------------- clocks

// Current wall-clock time since 1970-01-01T00:00:00Z.
fn time_now() TimeSpec {
    var ts = TimeSpec { sec: 0, nsec: 0 };
    if OS_MACOS {
        var tv: [2]i64;
        syscall(0x2000074, &tv, 0, 0);
        ts.sec = tv[0];
        ts.nsec = (tv[1] & 0xffffffff) * 1000; // tv_usec is 32 bits on macOS
        return ts;
    }
    var raw: [2]i64;
    syscall(TIME_SYS_CLOCK_GETTIME, 0, &raw);
    ts.sec = raw[0];
    ts.nsec = raw[1];
    return ts;
}

// Current wall-clock time in whole seconds since the Unix epoch.
fn time_unix() i64 { return time_now().sec; }

var time_tb_numer: u64;
var time_tb_denom: u64;

// Nanoseconds on a clock that never goes backwards, from an arbitrary start.
// Use differences between two readings to measure durations.
fn time_monotonic_ns() i64 {
    if OS_MACOS {
        var ticks: u64 = 0;
        syscall(0x2000074, 0, 0, &ticks);
        if time_tb_denom == 0 {
            var tb: [2]u32;
            syscall(0x1000059, &tb); // mach_timebase_info trap
            time_tb_numer = tb[0] as u64;
            time_tb_denom = tb[1] as u64;
            if time_tb_numer == 0 || time_tb_denom == 0 {
                time_tb_numer = 1;
                time_tb_denom = 1;
            }
        }
        if time_tb_numer == time_tb_denom { return ticks as i64; }
        // split to avoid overflowing 64 bits
        let whole = ticks / time_tb_denom;
        let part = ticks % time_tb_denom;
        return (whole * time_tb_numer + part * time_tb_numer / time_tb_denom) as i64;
    }
    var raw: [2]i64;
    syscall(TIME_SYS_CLOCK_GETTIME, 1, &raw);
    return raw[0] * TIME_NS_PER_SEC + raw[1];
}

// The monotonic clock as seconds and nanoseconds.
fn time_monotonic() TimeSpec {
    let ns = time_monotonic_ns();
    return TimeSpec { sec: ns / TIME_NS_PER_SEC, nsec: ns % TIME_NS_PER_SEC };
}

// Nanoseconds since an earlier time_monotonic_ns() reading.
fn time_since_ns(start: i64) i64 { return time_monotonic_ns() - start; }

// Difference a - b in nanoseconds.
fn time_diff_ns(a: TimeSpec, b: TimeSpec) i64 {
    return (a.sec - b.sec) * TIME_NS_PER_SEC + (a.nsec - b.nsec);
}

// ---------------------------------------------------------------- calendar

fn time_is_leap_year(year: i64) bool {
    return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
}

// Days in `month` (1..12) of `year`; 0 for an invalid month.
fn time_days_in_month(year: i64, month: i64) i64 {
    match month {
        1, 3, 5, 7, 8, 10, 12 => { return 31; }
        4, 6, 9, 11 => { return 30; }
        2 => {
            if time_is_leap_year(year) { return 29; }
            return 28;
        }
        else => { return 0; }
    }
    return 0;
}

// Days from 1970-01-01 to the given date (negative before it).
// The algorithm is Howard Hinnant's days_from_civil.
fn time_days_from_civil(year: i64, month: i64, day: i64) i64 {
    var y = year;
    if month <= 2 { y -= 1; }
    var era = y;
    if era < 0 { era -= 399; }
    era /= 400;
    let yoe = y - era * 400;
    var mp = month + 9;
    if month > 2 { mp = month - 3; }
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + doe - 719468;
}

// Seconds since the epoch for a UTC date and time. Fields are not
// range-checked; out-of-range hours, minutes and seconds simply add up.
fn time_from_date(year: i64, month: i64, day: i64, hour: i64, minute: i64, second: i64) i64 {
    return time_days_from_civil(year, month, day) * TIME_SECS_PER_DAY + hour * 3600 + minute * 60 + second;
}

// Seconds since the epoch for a DateTime (its weekday and yday are ignored).
fn time_from_datetime(dt: *DateTime) i64 {
    return time_from_date(dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second);
}

// Break seconds since the epoch into a UTC calendar date and time.
fn time_to_date(secs: i64) DateTime {
    var days = secs / TIME_SECS_PER_DAY;
    var rem = secs % TIME_SECS_PER_DAY;
    if rem < 0 {
        rem += TIME_SECS_PER_DAY;
        days -= 1;
    }
    var dt: DateTime;
    dt.hour = rem / 3600;
    dt.minute = rem / 60 % 60;
    dt.second = rem % 60;
    var wd = (days + 4) % 7; // 1970-01-01 was a Thursday
    if wd < 0 { wd += 7; }
    dt.weekday = wd;

    // Howard Hinnant's civil_from_days
    let z = days + 719468;
    var era = z;
    if era < 0 { era -= 146096; }
    era /= 146097;
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    dt.day = doy - (153 * mp + 2) / 5 + 1;
    if mp < 10 { dt.month = mp + 3; } else { dt.month = mp - 9; }
    dt.year = yoe + era * 400;
    if dt.month <= 2 { dt.year += 1; }
    dt.yday = days - time_days_from_civil(dt.year, 1, 1);
    return dt;
}

// The DateTime for a TimeSpec, keeping its nanoseconds.
fn time_to_date_ns(ts: TimeSpec) DateTime {
    var dt = time_to_date(ts.sec);
    dt.nsec = ts.nsec;
    return dt;
}

// "Sun".."Sat" for weekday 0..6, "???" otherwise.
fn time_weekday_name(weekday: i64) *u8 {
    match weekday {
        0 => { return "Sun"; }
        1 => { return "Mon"; }
        2 => { return "Tue"; }
        3 => { return "Wed"; }
        4 => { return "Thu"; }
        5 => { return "Fri"; }
        6 => { return "Sat"; }
        else => { return "???"; }
    }
    return "???";
}

// "Jan".."Dec" for month 1..12, "???" otherwise.
fn time_month_name(month: i64) *u8 {
    match month {
        1 => { return "Jan"; }
        2 => { return "Feb"; }
        3 => { return "Mar"; }
        4 => { return "Apr"; }
        5 => { return "May"; }
        6 => { return "Jun"; }
        7 => { return "Jul"; }
        8 => { return "Aug"; }
        9 => { return "Sep"; }
        10 => { return "Oct"; }
        11 => { return "Nov"; }
        12 => { return "Dec"; }
        else => { return "???"; }
    }
    return "???";
}

// ---------------------------------------------------------------- formatting

// Write `v` (>= 0) zero-padded to `width` digits at buf; returns digits written.
fn time_put_num(buf: *u8, v: i64, width: i64) i64 {
    var tmp: [20]u8;
    var n = 0;
    var x = v;
    loop {
        tmp[n] = (x % 10) as u8 + '0';
        n += 1;
        x /= 10;
        if x == 0 { break; }
    }
    while n < width {
        tmp[n] = '0';
        n += 1;
    }
    for i in 0..n { buf[i] = tmp[n - 1 - i]; }
    return n;
}

// Write a year: at least four digits, '-' before negative years.
fn time_put_year(buf: *u8, year: i64) i64 {
    if year < 0 {
        buf[0] = '-';
        return 1 + time_put_num(buf + 1, -year, 4);
    }
    return time_put_num(buf, year, 4);
}

// Format a DateTime as ISO-8601, "2026-11-27T09:05:00Z", with `digits`
// (0..9) fractional-second digits taken from its nsec: digits 3 gives
// "2026-11-27T09:05:00.123Z". Writes a NUL-terminated string to `buf`, which
// needs room for 31 bytes, and returns its length.
fn time_format_datetime(dt: *DateTime, digits: i64, buf: *u8) i64 {
    var n = time_put_year(buf, dt.year);
    buf[n] = '-'; n += 1;
    n += time_put_num(buf + n, dt.month, 2);
    buf[n] = '-'; n += 1;
    n += time_put_num(buf + n, dt.day, 2);
    buf[n] = 'T'; n += 1;
    n += time_put_num(buf + n, dt.hour, 2);
    buf[n] = ':'; n += 1;
    n += time_put_num(buf + n, dt.minute, 2);
    buf[n] = ':'; n += 1;
    n += time_put_num(buf + n, dt.second, 2);
    if digits > 0 {
        var d = digits;
        if d > 9 { d = 9; }
        var frac = dt.nsec;
        for i in 0..9 - d { frac /= 10; }
        buf[n] = '.'; n += 1;
        n += time_put_num(buf + n, frac, d);
    }
    buf[n] = 'Z'; n += 1;
    buf[n] = 0;
    return n;
}

// ISO-8601 UTC for seconds since the epoch: "1970-01-01T00:00:00Z".
// `buf` needs 21 bytes for years 0..9999. Returns the length.
fn time_format_iso(secs: i64, buf: *u8) i64 {
    var dt = time_to_date(secs);
    return time_format_datetime(&dt, 0, buf);
}

// ISO-8601 UTC with `digits` (0..9) fractional digits for a TimeSpec.
fn time_format_iso_ns(ts: TimeSpec, digits: i64, buf: *u8) i64 {
    var dt = time_to_date_ns(ts);
    return time_format_datetime(&dt, digits, buf);
}

// The date format of HTTP headers (RFC 7231 IMF-fixdate):
// "Sun, 06 Nov 1994 08:49:37 GMT". `buf` needs 30 bytes. Returns the length.
fn time_format_http(secs: i64, buf: *u8) i64 {
    let dt = time_to_date(secs);
    let wd = time_weekday_name(dt.weekday);
    mem_copy(buf, wd, 3);
    buf[3] = ',';
    buf[4] = ' ';
    var n = 5;
    n += time_put_num(buf + n, dt.day, 2);
    buf[n] = ' '; n += 1;
    mem_copy(buf + n, time_month_name(dt.month), 3);
    n += 3;
    buf[n] = ' '; n += 1;
    n += time_put_year(buf + n, dt.year);
    buf[n] = ' '; n += 1;
    n += time_put_num(buf + n, dt.hour, 2);
    buf[n] = ':'; n += 1;
    n += time_put_num(buf + n, dt.minute, 2);
    buf[n] = ':'; n += 1;
    n += time_put_num(buf + n, dt.second, 2);
    mem_copy(buf + n, " GMT", 5);
    return n + 4;
}

// ---------------------------------------------------------------- parsing

// Read exactly `count` digits at s[*pos]; -1 if they are not all digits.
fn time_get_num(s: *u8, pos: *i64, count: i64) i64 {
    var v = 0;
    for i in 0..count {
        let c = s[*pos];
        if c < '0' || c > '9' { return -1; }
        v = v * 10 + (c - '0') as i64;
        *pos += 1;
    }
    return v;
}

// Parse an ISO-8601 date-time: "YYYY-MM-DD", "YYYY-MM-DDTHH:MM", or
// "YYYY-MM-DDTHH:MM:SS" with an optional fraction (".123", ignored), followed
// optionally by "Z" or an offset "+hh:mm" / "-hh:mm". A space may replace
// the 'T'. Without a zone the time is taken as UTC. Stores seconds since the
// epoch in `out` and returns true when the whole string was understood.
fn time_parse_iso(s: *u8, out: *i64) bool {
    var p = 0;
    let year = time_get_num(s, &p, 4);
    if year < 0 || s[p] != '-' { return false; }
    p += 1;
    let month = time_get_num(s, &p, 2);
    if month < 1 || month > 12 || s[p] != '-' { return false; }
    p += 1;
    let day = time_get_num(s, &p, 2);
    if day < 1 || day > time_days_in_month(year, month) { return false; }
    var hour = 0;
    var minute = 0;
    var second = 0;
    var offset = 0;
    if s[p] == 'T' || s[p] == 't' || s[p] == ' ' {
        p += 1;
        hour = time_get_num(s, &p, 2);
        if hour < 0 || hour > 23 || s[p] != ':' { return false; }
        p += 1;
        minute = time_get_num(s, &p, 2);
        if minute < 0 || minute > 59 { return false; }
        if s[p] == ':' {
            p += 1;
            second = time_get_num(s, &p, 2);
            if second < 0 || second > 60 { return false; }
            if s[p] == '.' || s[p] == ',' {
                p += 1;
                if s[p] < '0' || s[p] > '9' { return false; }
                while s[p] >= '0' && s[p] <= '9' { p += 1; }
            }
        }
        if s[p] == 'Z' || s[p] == 'z' {
            p += 1;
        } else if s[p] == '+' || s[p] == '-' {
            let sign = s[p];
            p += 1;
            let oh = time_get_num(s, &p, 2);
            if oh < 0 || oh > 23 { return false; }
            var om = 0;
            if s[p] == ':' { p += 1; }
            if s[p] >= '0' && s[p] <= '9' {
                om = time_get_num(s, &p, 2);
                if om < 0 || om > 59 { return false; }
            }
            offset = oh * 3600 + om * 60;
            if sign == '-' { offset = -offset; }
        }
    }
    if s[p] != 0 { return false; }
    *out = time_from_date(year, month, day, hour, minute, second) - offset;
    return true;
}
