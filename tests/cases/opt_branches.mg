// Optimizer stress test: conditional moves, branch folding, bit tests, jump tables, extensions.
// Every result is compared with the C reference in tests/ref/opt_branches.c.

var vals: [12]i64 = [0, 1, -1, 2, -2, 7, -7, 100, -100, 9223372036854775807, -9223372036854775807, 42];
var fvals: [6]f64;
var hist: [8]i64;
var mem8: [8]i8;

fn show(name: *u8, v: i64) { println(name, " ", v); }

fn imin(a: i64, b: i64) i64 {
    if a < b { return a; }
    return b;
}
fn imax(a: i64, b: i64) i64 {
    if a > b { return a; }
    return b;
}
fn iabs(x: i64) i64 {
    if x < 0 { return -x; }
    return x;
}
fn clamp(x: i64, lo: i64, hi: i64) i64 { return imin(imax(x, lo), hi); }
fn sign(x: i64) i64 {
    if x > 0 { return 1; }
    if x < 0 { return -1; }
    return 0;
}
fn umin(a: u64, b: u64) u64 {
    if a < b { return a; }
    return b;
}
fn between(x: i64) bool { return x > 3 && x < 10; }
fn is_small(x: i64) bool {
    if x < -5 { return false; }
    if x > 5 { return false; }
    return true;
}

// the assigned variable is also an operand of the comparison
fn raise_to(a: i64, b: i64) i64 {
    var x = a;
    if x < b { x = b; }
    if x < 0 { x = -x; }
    return x;
}

fn swap_if(c: bool, a: i64, b: i64) i64 {
    var x = a;
    var y = b;
    if c { x = y; } else { y = x; }
    return x * 1000 + y;
}

fn two_results(a: i64, b: i64) i64 {
    var lo = a;
    var hi = b;
    if b < a {
        lo = b;
        hi = a;
    }
    return hi * 100000 + lo;
}

fn nested(a: i64, b: i64, c: i64) i64 {
    var r = 0;
    if a < b {
        if b < c { r = 1; } else { r = 2; }
    } else {
        r = 3;
    }
    return r;
}

fn fsel(a: f64, b: f64) i64 {
    var r = 0;
    if a > b { r += 1; }
    if a < b { r += 2; }
    if a >= b { r += 4; }
    if a <= b { r += 8; }
    if a == b { r += 16; }
    if a != b { r += 32; }
    var pick = 7;
    if a > b { pick = 9; }
    var other = 0;
    if a <= b { other = 5; } else { other = 6; }
    return r * 100 + pick * 10 + other;
}

fn bits(x: i64) i64 {
    var r = 0;
    if x & 0x10 != 0 { r += 1; }
    if x & 0xff00 == 0 { r += 2; }
    if x & 0x10000000000 != 0 { r += 4; }
    if x & -8 == 0 { r += 8; }
    if x & 0x80000000 != 0 { r += 16; }
    if x & 3 == 3 { r += 32; }
    let low = x & 1 == 0;
    if low { r += 64; }
    return r;
}

fn dense(x: i64) i64 {
    match x {
        0 => { return 10; }
        1 => { return 11; }
        2, 3 => { return 23; }
        4 => { return 14; }
        5 => { return 15; }
        7 => { return 17; }
        8, 9, 10 => { return 30; }
        else => { return -1; }
    }
}

fn negative(x: i64) i64 {
    var r = 0;
    match x {
        -3 => { r = 1; }
        -2 => { r = 2; }
        -1 => { r = 3; }
        0 => { r = 4; }
        1 => { r = 5; }
        2 => { r = 6; }
        3 => { r = 7; }
    }
    return r;
}

fn sparse(x: i64) i64 {
    match x {
        1 => { return 1; }
        100 => { return 2; }
        10000 => { return 3; }
        1000000 => { return 4; }
        -5 => { return 5; }
        else => { return 0; }
    }
}

fn letter(c: u8) i64 {
    match c {
        'a', 'e', 'i', 'o', 'u' => { return 1; }
        'b', 'c', 'd', 'f', 'g' => { return 2; }
        'x', 'y', 'z' => { return 3; }
        '0', '1', '2', '3', '4', '5', '6', '7', '8', '9' => { return 4; }
        ' ' => { return 5; }
        else => { return 0; }
    }
}

// Extensions: a sign-extended narrow value changes when it is widened as unsigned.
fn widen(i: i64) i64 {
    let s8 = mem8[i];
    let a = (s8 as u32) as i64;
    let b = (s8 as u16) as i64;
    let c = (s8 as i16) as i64;
    let d = ((s8 as u8) as i8) as i64;
    let e = (s8 as u64 >> 60) as i64;
    let s32 = (s8 as i32) * 16777216;
    let f = (s32 as u32) as i64;
    let g = (s32 as i64) + ((s32 as u8) as i64);
    return a + b * 3 + c * 5 + d * 7 + e * 11 + f * 13 + g * 17;
}

fn main() {
    fvals[0] = 0.0;
    fvals[1] = 1.5;
    fvals[2] = -1.5;
    fvals[3] = 1.5;
    fvals[4] = 0.0 / fvals[0]; // NaN
    fvals[5] = 1.0e300;
    for i in 0..8 { mem8[i] = (i * 37 - 100) as i8; }

    var acc = 0;
    for i in 0..12 {
        for j in 0..12 {
            let a = vals[i];
            let b = vals[j];
            acc = acc * 31 + imin(a, b) + imax(a, b) * 3 + raise_to(a, b) * 5 + two_results(a & 0xffff, b & 0xffff);
            acc = acc * 31 + (umin(a as u64, b as u64) as i64) + swap_if(a < b, i, j) + nested(a, b, vals[(i + j) % 12]);
            if between(a) || is_small(b) { acc += 1; }
            if between(a) && !is_small(b) { acc += 1000; }
            hist[(sign(a) + sign(b) + 2) & 7] += 1;
        }
        acc = acc * 31 + iabs(vals[i]) + clamp(vals[i], -5, 50) + sign(vals[i]) + bits(vals[i]) + bits(vals[i] * 1099511627793);
    }
    show("select", acc);
    show("hist", hist[0] + hist[1] * 10 + hist[2] * 100 + hist[3] * 1000 + hist[4] * 10000);

    var facc = 0;
    for i in 0..6 {
        for j in 0..6 { facc = facc * 7 + fsel(fvals[i], fvals[j]); }
    }
    show("fsel", facc);

    var m = 0;
    for x in -6..14 { m = m * 13 + dense(x) + negative(x) * 3; }
    show("match dense", m);
    show("match sparse", sparse(1) + sparse(100) * 10 + sparse(10000) * 100 + sparse(1000000) * 1000 + sparse(-5) * 10000 + sparse(2) + sparse(-4));
    show("match big", dense(1000000000000) + dense(-1000000000000) + negative(4294967296) + negative(-4294967295));
    let text = "a quick 42 zebra ate 7 figs!";
    var k = 0;
    var cls = 0;
    while text[k] != 0 {
        cls = cls * 6 + letter(text[k]);
        k += 1;
    }
    show("letters", cls);

    var w = 0;
    for i in 0..8 { w = w * 3 + widen(i); }
    show("widen", w);
}
