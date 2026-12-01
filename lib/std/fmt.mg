// std/fmt - the run time of the formatting built-ins printf, printfln, eprintf,
// eprintfln and format (see "Formatted output" in docs/language.md).
//
// std/core imports this file, so it is always there. Programs do not call the
// rt_fmt_* functions themselves: the compiler checks each format string and turns
// it into calls of them. The one thing meant for programs is FmtOut, a destination
// of their own for `format`:
//
//     fn to_fd(out: *FmtOut, p: *u8, n: i64) { sys_write(out.ctx as i64, p, n); }
//     var out = FmtOut { write: to_fd, ctx: 2 as *void };
//     format(&out, "{} of {}\n", done, total);
//
// Names: FmtOut, rt_fmt_*.

// A destination for formatted text: every piece of the text goes to `write`.
struct FmtOut {
    write: fn(*FmtOut, *u8, i64), // receives the text, piece by piece
    ctx: *void,                   // free for `write` (format into a StrBuf: the StrBuf)
    buf: *u8,                     // the built-in destinations' buffer ...
    cap: i64,                     // ... its size ...
    used: i64,                    // ... and how much of it holds text
    len: i64,                     // bytes produced so far
}

// ---------------------------------------------------------------- the spec word
//
// The compiler packs a placeholder's spec into one integer:
//   bits  0..7   type: 0 (default), 'd', 'x', 'X', 'b', 'o', 'c', or 'p' (a pointer's 0x... form)
//   bits  8..15  fill character (0: space)
//   bits 16..17  alignment: 0 default, 1 left, 2 right, 3 centre
//   bit  18      `+`     bit 19  `#`     bit 20  `0`
//   bits 24..39  width
//   bits 40..55  precision + 1 (0: none)

const RT_FMT_PLUS = 0x40000;
const RT_FMT_ALT = 0x80000;
const RT_FMT_ZERO = 0x100000;

fn rt_fmt_width(spec: i64) i64 { return (spec >> 24) & 0xffff; }
fn rt_fmt_prec(spec: i64) i64 { return ((spec >> 40) & 0xffff) - 1; }

// ---------------------------------------------------------------- output

fn rt_fmt_put(out: *FmtOut, p: *u8, n: i64) {
    if n <= 0 { return; }
    out.write(out, p, n);
    out.len += n;
}

// The literal text between placeholders.
fn rt_fmt_bytes(out: *FmtOut, p: *u8, n: i64) { rt_fmt_put(out, p, n); }

fn rt_fmt_repeat(out: *FmtOut, c: u8, n: i64) {
    var chunk: [32]u8 = undefined;
    var k = n;
    if k > 32 { mem_fill(&chunk, c, 32); } else if k > 0 { mem_fill(&chunk, c, k); }
    while k > 0 {
        var m = k;
        if m > 32 { m = 32; }
        rt_fmt_put(out, &chunk, m);
        k -= m;
    }
}

// Code points in n bytes of UTF-8 (bytes that do not continue a sequence).
fn rt_fmt_points(p: *u8, n: i64) i64 {
    var c = 0;
    for i in 0..n {
        if (p[i] & 0xc0) != 0x80 { c += 1; }
    }
    return c;
}

// Write prefix (a sign and/or 0x) and body, padded to the spec's width. `points` is the
// body's width; `numeric` selects the default alignment (right) and allows `0` padding.
fn rt_fmt_emit(out: *FmtOut, pre: *u8, npre: i64, body: *u8, nbody: i64, points: i64, spec: i64, numeric: bool) {
    let pad = rt_fmt_width(spec) - npre - points;
    if pad <= 0 {
        rt_fmt_put(out, pre, npre);
        rt_fmt_put(out, body, nbody);
        return;
    }
    if numeric && (spec & RT_FMT_ZERO) != 0 {
        rt_fmt_put(out, pre, npre);
        rt_fmt_repeat(out, '0', pad);
        rt_fmt_put(out, body, nbody);
        return;
    }
    var fill = ((spec >> 8) & 0xff) as u8;
    if fill == 0 { fill = ' '; }
    var align = (spec >> 16) & 3;
    if align == 0 {
        if numeric { align = 2; } else { align = 1; }
    }
    var before = 0;
    if align == 2 { before = pad; } else if align == 3 { before = pad / 2; }
    rt_fmt_repeat(out, fill, before);
    rt_fmt_put(out, pre, npre);
    rt_fmt_put(out, body, nbody);
    rt_fmt_repeat(out, fill, pad - before);
}

// ---------------------------------------------------------------- integers

// mag in the base the spec asks for, with `sign` (0, '-' or '+') in front.
fn rt_fmt_digits(out: *FmtOut, mag: u64, sign: u8, spec: i64) {
    let ty = (spec & 0xff) as u8;
    if ty == 'c' {
        var ch: [1]u8 = [(mag & 0xff) as u8];
        rt_fmt_emit(out, "", 0, &ch, 1, 1, spec, false);
        return;
    }
    var base: u64 = 10;
    var digits = "0123456789abcdef";
    var pre: [3]u8 = undefined;
    var npre = 0;
    if sign != 0 {
        pre[0] = sign;
        npre = 1;
    }
    if ty == 'x' || ty == 'X' || ty == 'p' { base = 16; } else if ty == 'b' { base = 2; } else if ty == 'o' { base = 8; }
    if ty == 'X' { digits = "0123456789ABCDEF"; }
    if ty == 'p' || ((spec & RT_FMT_ALT) != 0 && base != 10) {
        pre[npre] = '0';
        if base == 16 { pre[npre + 1] = 'x'; } else if base == 2 { pre[npre + 1] = 'b'; } else { pre[npre + 1] = 'o'; }
        npre += 2;
    }
    var buf: [64]u8 = undefined;
    var i = 64;
    var v = mag;
    loop {
        let q = v / base;
        i -= 1;
        buf[i] = digits[(v - q * base) as i64];
        v = q;
        if v == 0 { break; }
    }
    rt_fmt_emit(out, &pre, npre, &buf[i], 64 - i, 64 - i, spec, true);
}

fn rt_fmt_int(out: *FmtOut, x: i64, spec: i64) {
    if x < 0 {
        if (spec & 0xff) == 'd' || (spec & 0xff) == 0 {
            rt_fmt_digits(out, 0 - x as u64, '-', spec);
            return;
        }
        rt_fmt_digits(out, x as u64, 0, spec); // hex, binary, octal, char: the bits as they are
        return;
    }
    var sign: u8 = 0;
    if (spec & RT_FMT_PLUS) != 0 { sign = '+'; }
    rt_fmt_digits(out, x as u64, sign, spec);
}

fn rt_fmt_uint(out: *FmtOut, x: u64, spec: i64) {
    var sign: u8 = 0;
    if (spec & RT_FMT_PLUS) != 0 { sign = '+'; }
    rt_fmt_digits(out, x, sign, spec);
}

// ---------------------------------------------------------------- floats

// Decimal digits of v into buf (backwards from its end); returns where they start.
fn rt_fmt_u64_back(buf: *u8, end: i64, v: u64) i64 {
    var i = end;
    var x = v;
    loop {
        let q = x / 10;
        i -= 1;
        buf[i] = (x - q * 10) as u8 + '0';
        x = q;
        if x == 0 { break; }
    }
    return i;
}

// The digits of a finite v >= 0 into buf (at least 64 bytes); returns their number.
// prec < 0: as print_float (up to 6 decimals, trailing zeros dropped, 1.5e20 from 1e15 on);
// otherwise as print_fixed (exactly prec decimals, at most 18).
fn rt_fmt_float_text(buf: *u8, x: f64, prec: i64) i64 {
    var v = x;
    var exponent = 0;
    var nd = prec;
    var scale: u64 = 1000000;
    if prec < 0 {
        if v >= 1.0e15 {
            while v >= 10.0 {
                v /= 10.0;
                exponent += 1;
            }
        }
    } else {
        if nd > 18 { nd = 18; }
        while v >= 18446744073709551616.0 {
            v /= 10.0;
            exponent += 1;
        }
        scale = 1;
        for i in 0..nd { scale *= 10; }
    }
    var whole = v as u64;
    var frac = ((v - whole as f64) * scale as f64 + 0.5) as u64;
    if frac >= scale {
        whole += 1;
        frac -= scale;
    }
    var tmp: [24]u8 = undefined;
    let ws = rt_fmt_u64_back(&tmp, 24, whole);
    var n = 24 - ws;
    mem_copy(buf, &tmp[ws], n);
    var fd = nd; // decimals to show
    if prec < 0 {
        fd = 6;
        if frac == 0 { fd = 0; }
    }
    if fd > 0 {
        var digits: [20]u8 = undefined;
        var i = fd;
        while i > 0 {
            let q = frac / 10;
            i -= 1;
            digits[i] = (frac - q * 10) as u8 + '0';
            frac = q;
        }
        if prec < 0 {
            while digits[fd - 1] == '0' { fd -= 1; }
        }
        buf[n] = '.';
        mem_copy(buf + n + 1, &digits, fd);
        n += fd + 1;
    }
    if exponent > 0 {
        buf[n] = 'e';
        let es = rt_fmt_u64_back(&tmp, 24, exponent as u64);
        mem_copy(buf + n + 1, &tmp[es], 24 - es);
        n += 1 + 24 - es;
    }
    return n;
}

fn rt_fmt_float(out: *FmtOut, x: f64, spec: i64) {
    var buf: [64]u8 = undefined;
    if x != x {
        rt_fmt_emit(out, "", 0, "nan", 3, 3, spec & ~RT_FMT_ZERO, true);
        return;
    }
    var v = x;
    var sign: [1]u8 = ['+'];
    var nsign = 0;
    if (spec & RT_FMT_PLUS) != 0 { nsign = 1; }
    if v < 0.0 {
        sign[0] = '-';
        nsign = 1;
        v = -v;
    }
    if v > 1.7976931348623157e308 {
        rt_fmt_emit(out, &sign, nsign, "inf", 3, 3, spec & ~RT_FMT_ZERO, true);
        return;
    }
    let n = rt_fmt_float_text(&buf, v, rt_fmt_prec(spec));
    rt_fmt_emit(out, &sign, nsign, &buf, n, n, spec, true);
}

// ---------------------------------------------------------------- text

// n bytes at p (n < 0: a C string); the precision keeps at most that many code points.
fn rt_fmt_str(out: *FmtOut, p: *u8, n: i64, spec: i64) {
    var len = n;
    if len < 0 { len = strlen(p); }
    let prec = rt_fmt_prec(spec);
    if prec >= 0 {
        var c = 0;
        var i = 0;
        while i < len {
            if (p[i] & 0xc0) != 0x80 {
                if c == prec { break; }
                c += 1;
            }
            i += 1;
        }
        len = i;
    }
    if rt_fmt_width(spec) == 0 {
        rt_fmt_put(out, p, len);
        return;
    }
    rt_fmt_emit(out, "", 0, p, len, rt_fmt_points(p, len), spec, false);
}

fn rt_fmt_bool(out: *FmtOut, b: bool, spec: i64) {
    if b { rt_fmt_str(out, "true", 4, spec); } else { rt_fmt_str(out, "false", 5, spec); }
}

// ---------------------------------------------------------------- the built-in destinations

// printf, printfln: the buffered standard output of print and println.
fn rt_fmt_to_stdout(out: *FmtOut, p: *u8, n: i64) { print_bytes(p, n); }

// eprintf, eprintfln: standard error, collected in out.buf and written in as few calls as possible.
fn rt_fmt_to_stderr(out: *FmtOut, p: *u8, n: i64) {
    if out.used + n > out.cap { rt_fmt_end_stderr(out); }
    if n >= out.cap {
        sys_write(STDERR, p, n);
        return;
    }
    mem_copy(out.buf + out.used, p, n);
    out.used += n;
}

fn rt_fmt_end_stderr(out: *FmtOut) {
    if out.used > 0 { sys_write(STDERR, out.buf, out.used); }
    out.used = 0;
}

// format(buf, ...): as much as fits, always leaving room for the NUL.
fn rt_fmt_to_buf(out: *FmtOut, p: *u8, n: i64) {
    var room = out.cap - 1 - out.used;
    if room <= 0 { return; }
    if n < room { room = n; }
    mem_copy(out.buf + out.used, p, room);
    out.used += room;
}

// Terminate the text; the result of format(buf, ...) is the length of the whole text.
fn rt_fmt_end_buf(out: *FmtOut) i64 {
    if out.cap > 0 { out.buf[out.used] = 0; }
    return out.len;
}
