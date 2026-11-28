// std/time: clocks (checked for sanity, not printed) and calendar conversions.
import "std/time";
import "std/os";

fn show(secs: i64) {
    var buf: [40]u8;
    time_format_iso(secs, &buf[0]);
    var http: [40]u8;
    time_format_http(secs, &http[0]);
    let dt = time_to_date(secs);
    println(secs, " = ", &buf[0], " = ", &http[0], " (yday ", dt.yday, ")");
}

fn parse(s: *u8) {
    var v = 0;
    if time_parse_iso(s, &v) { println("parse ", s, " -> ", v); }
    else { println("parse ", s, " -> rejected"); }
}

fn main() i64 {
    // ---- clocks
    let now = time_now();
    check_bool("wall clock after 2024 and before 2100",
               now.sec > time_from_date(2024, 1, 1, 0, 0, 0) && now.sec < time_from_date(2100, 1, 1, 0, 0, 0));
    check_bool("nanoseconds in range", now.nsec >= 0 && now.nsec < 1000000000);
    check_bool("time_unix agrees", time_unix() - now.sec >= 0 && time_unix() - now.sec < 5);

    var prev = time_monotonic_ns();
    var never_back = true;
    for i in 0..100000 {
        let t = time_monotonic_ns();
        if t < prev { never_back = false; }
        prev = t;
    }
    check_bool("monotonic never goes back", never_back);
    let m = time_monotonic();
    check_bool("monotonic split", m.nsec >= 0 && m.nsec < 1000000000 && m.sec >= 0);

    let start = time_monotonic_ns();
    let wall0 = time_now();
    os_sleep_ms(30);
    let slept = time_since_ns(start);
    let wall = time_diff_ns(time_now(), wall0);
    check_bool("sleep 30 ms measured", slept >= 25000000 && slept < 3000000000);
    check_bool("wall clock moved too", wall >= 20000000 && wall < 3000000000);

    // ---- calendar
    show(0);
    show(951782400);        // 2000-02-29
    show(1234567890);
    show(1700000000);
    show(2147483647);       // the 32-bit limit
    show(2147483648);
    show(4102444800);       // 2100-01-01
    show(-1);
    show(-86400 * 365);
    show(-2208988800);      // 1900-01-01
    show(253402300799);     // 9999-12-31T23:59:59
    show(-62135596800);     // 0001-01-01
    show(-62167219200);     // 0000-01-01
    show(-62198755200);     // year -1

    println("leap: 1900 ", time_is_leap_year(1900), ", 2000 ", time_is_leap_year(2000),
            ", 2024 ", time_is_leap_year(2024), ", 2026 ", time_is_leap_year(2026));
    println("days in Feb 2024 ", time_days_in_month(2024, 2), ", Feb 2100 ", time_days_in_month(2100, 2),
            ", Apr ", time_days_in_month(2026, 4), ", month 13 ", time_days_in_month(2026, 13));
    println("days from civil: ", time_days_from_civil(1970, 1, 1), " ", time_days_from_civil(2000, 3, 1), " ",
            time_days_from_civil(1969, 12, 31));
    println(time_weekday_name(0), " ", time_weekday_name(6), " ", time_month_name(1), " ", time_month_name(12),
            " ", time_month_name(0));

    // fractions
    var buf: [40]u8;
    let ts = TimeSpec { sec: 1700000000, nsec: 123456789 };
    time_format_iso_ns(ts, 3, &buf[0]);
    print(&buf[0], " ");
    time_format_iso_ns(ts, 9, &buf[0]);
    print(&buf[0], " ");
    println("length ", time_format_iso_ns(ts, 6, &buf[0]), " ", &buf[0]);

    // every day from 1600 to 2400 round-trips and follows the previous one
    var ok = true;
    var d = time_days_from_civil(1600, 1, 1);
    var last = time_to_date((d - 1) * 86400);
    let end = time_days_from_civil(2400, 12, 31);
    var count = 0;
    while d <= end {
        let dt = time_to_date(d * 86400 + 43210);
        if time_days_from_civil(dt.year, dt.month, dt.day) != d { ok = false; }
        if dt.hour != 12 || dt.minute != 0 || dt.second != 10 { ok = false; }
        let next_day = dt.day == last.day + 1 && dt.month == last.month && dt.year == last.year;
        let next_month = dt.day == 1 && last.day == time_days_in_month(last.year, last.month)
                         && (dt.month == last.month + 1 && dt.year == last.year || dt.month == 1 && last.month == 12 && dt.year == last.year + 1);
        if !next_day && !next_month { ok = false; }
        if dt.weekday != (last.weekday + 1) % 7 { ok = false; }
        if time_from_datetime(&dt) != d * 86400 + 43210 { ok = false; }
        last = dt;
        d += 1;
        count += 1;
    }
    println("checked ", count, " consecutive days: ", ok);

    // parsing
    parse("1970-01-01T00:00:00Z");
    parse("2026-11-27T09:05:00Z");
    parse("2026-11-27T10:05:00+01:00");
    parse("2026-11-27T04:05-0500");
    parse("2000-02-29");
    parse("2026-11-27 09:05:00.250Z");
    parse("2001-02-29");
    parse("2026-13-01");
    parse("2026-11-27T25:00:00Z");
    parse("2026-11-27T09:05:00Zjunk");
    return 0;
}

fn check_bool(what: *u8, ok: bool) { println(what, ": ", ok); }
