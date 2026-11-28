// clock: print the current UTC time.
//     magnesium run examples/clock.mg            # now
//     magnesium run examples/clock.mg 1234567890 # a given Unix time
import "std/time";

fn main(argc: i64, argv: **u8) i64 {
    var ts = time_now();
    if argc > 1 {
        ts = TimeSpec { sec: parse_int(argv[1]), nsec: 0 };
    }
    var buf: [40]u8;
    time_format_iso_ns(ts, 3, &buf[0]);
    println(&buf[0]);
    let dt = time_to_date(ts.sec);
    time_format_http(ts.sec, &buf[0]);
    println("  http:     ", &buf[0]);
    println("  unix:     ", ts.sec);
    println("  weekday:  ", time_weekday_name(dt.weekday), ", day ", dt.yday + 1, " of ", dt.year);
    return 0;
}
