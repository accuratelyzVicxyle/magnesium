// format into a buffer, a StrBuf and a FmtOut of the program's own; eprintf to stderr.
import "std/str";

// A FmtOut that counts the pieces it receives and prints them in brackets.
fn bracket_write(out: *FmtOut, p: *u8, n: i64) {
    let count = out.ctx as *i64;
    *count += 1;
    print("[");
    print_bytes(p, n);
    print("]");
}

fn main() {
    // a fixed buffer: snprintf rules (cut to fit, always NUL-terminated, returns the full length)
    var buf: [16]u8;
    let n = format(&buf, "{}+{}={}", 20, 22, 42);
    printfln("{} \"{}\"", n, &buf);
    let m = format(&buf, "{:>10}|{:<10}|", "right", "left");
    printfln("{} \"{}\" {}", m, &buf, strlen(&buf));
    var tiny: [1]u8;
    tiny[0] = 'x';
    printfln("{} {}", format(&tiny, "abc"), tiny[0]);
    let empty: []u8 = buf[0..0];
    printfln("{}", format(empty, "nothing {}", 1));
    let part: []u8 = buf[4..10];
    printfln("{} \"{}\" \"{}\"", format(part, "{:x}", 0xabcdef12), &buf[4], &buf);

    // a StrBuf grows as needed; format returns the bytes appended
    var sb: StrBuf;
    var total = 0;
    for i in 0..5 { total += format(&sb, "{:02}:{:<3}|", i, i * i); }
    printfln("{} {} \"{}\"", total, sb.len(), sb.str());
    sb.clear();
    format(&sb, "{:.3} {} {:c}", 3.14159, true, 'z');
    printfln("\"{}\"", sb.str());
    sb.free();

    // a destination of our own
    var pieces: i64 = 0;
    var out = FmtOut { write: bracket_write, ctx: &pieces as *void };
    let k = format(&out, "a{}b{:>3}c", 1, 2);
    printfln(" -> {} bytes, {} pieces, len {}", k, pieces, out.len);
    let k2 = format(&out, "{}", "again");
    printfln(" -> {} bytes, {} pieces, len {}", k2, pieces, out.len);

    // standard error: stdout is flushed first, so the two stay in order
    print("before ");
    eprintfln("err {} {:.2} {:>5}", 1, 2.5, "x");
    printfln("after");
    eprintf("no newline, ");
    eprintfln("then {}", "newline");
    // longer than eprintf's 256-byte buffer
    var long: [300]u8;
    for i in 0..299 { long[i] = 'a' + (i % 26) as u8; }
    long[299] = 0;
    eprintfln("{:.40}...{}", &long, strlen(&long));
    eprintfln("{}", &long);
    eprintfln("{:>310}|", "end");
}
