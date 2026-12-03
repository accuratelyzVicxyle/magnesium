// Calls through closures exercise the hidden last argument (the closure's address) on both
// targets: plain functions converted to closures ignore it, capturing closures read it. Here
// with more arguments than registers (so it goes on the stack), floats mixed in, aggregate
// results (hidden result pointer first), aggregate parameters, calls through struct fields,
// vectors and returned closures (after the function that made them returned), and register
// pressure. Every result is checked against the same computation without closures.
import "std/vec";

struct Big { a: i64, b: i64, c: i64, d: f64 }

// 8 integer and 9 float parameters: register and stack arguments on both targets
fn plain17(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64,
           x1: f64, x2: f64, x3: f64, x4: f64, x5: f64, x6: f64, x7: f64, x8: f64, x9: f64) f64 {
    return (a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h) as f64 +
           x1 + 2.0 * x2 + 3.0 * x3 + 4.0 * x4 + 5.0 * x5 + 6.0 * x6 + 7.0 * x7 + 8.0 * x8 + 9.0 * x9;
}

type F17 = |i64, i64, i64, i64, i64, i64, i64, i64, f64, f64, f64, f64, f64, f64, f64, f64, f64| f64;

fn call17(f: F17, k: i64) f64 {
    return f(k, k + 1, k + 2, k + 3, k + 4, k + 5, k + 6, k + 7, 0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5);
}

fn make17(base: i64, scale: f64) F17 {
    return |a, b, c, d, e, f, g, h, x1, x2, x3, x4, x5, x6, x7, x8, x9|
        plain17(a, b, c, d, e, f, g, h, x1, x2, x3, x4, x5, x6, x7, x8, x9) * scale + base as f64;
}

// 9 integer parameters, one of them an aggregate, and an aggregate result
fn plain_big(p: Big, a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64) Big {
    return Big { a: p.a + a + h, b: p.b + b + c, c: p.c + d + e + f + g, d: p.d * 2.0 };
}

type FBig = |Big, i64, i64, i64, i64, i64, i64, i64, i64| Big;

fn make_big(off: i64) FBig {
    return |p, a, b, c, d, e, f, g, h| {
        let r = plain_big(p, a, b, c, d, e, f, g, h);
        return Big { a: r.a + off, b: r.b, c: r.c, d: r.d };
    };
}

fn call_big(f: FBig, k: i64) Big {
    return f(Big { a: 1, b: 2, c: 3, d: 1.25 }, k, k + 1, k + 2, k + 3, k + 4, k + 5, k + 6, k + 7);
}

// a tuple result and float/integer arguments interleaved
fn tuple_maker(t: (i64, f64)) |i64, f64, i32, f32| (i64, f64, i64) {
    return |i, x, j, y| (t.0 + i + j as i64, t.1 * x + y as f64, i * 1000);
}

struct Holder { f: F17, g: |i64| i64, h: FBig }

fn check(what: *u8, got: f64, want: f64) {
    if got == want { println(what, " ok ", got); } else { println(what, " WRONG ", got, " want ", want); }
}

fn main() {
    let direct = plain17(1, 2, 3, 4, 5, 6, 7, 8, 0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5);
    check("fn as closure", call17(plain17, 1), direct);
    check("capturing", call17(make17(100, 2.0), 1), direct * 2.0 + 100.0);
    let h = Holder { f: make17(7, 1.0), g: |x| x * 3, h: make_big(1000) };
    check("struct field", call17(h.f, 1), direct + 7.0);
    check("field call", h.f(1, 2, 3, 4, 5, 6, 7, 8, 0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5), direct + 7.0);
    var fs = Vec[F17].new();
    fs.push(plain17);
    fs.push(make17(1, 1.0));
    fs.push(make17(2, 0.5));
    check("vec 0", call17(fs.get(0), 1), direct);
    check("vec 1", call17(fs.get(1), 1), direct + 1.0);
    check("vec 2", call17(fs.get(2), 1), direct * 0.5 + 2.0);

    // aggregate parameter and result
    let want = plain_big(Big { a: 1, b: 2, c: 3, d: 1.25 }, 10, 11, 12, 13, 14, 15, 16, 17);
    let got = call_big(h.h, 10);
    check("big a", got.a as f64, (want.a + 1000) as f64);
    check("big b+c", (got.b + got.c) as f64, (want.b + want.c) as f64);
    check("big d", got.d, want.d);
    let pb = call_big(plain_big, 10);
    check("plain big", (pb.a + pb.b + pb.c) as f64, (want.a + want.b + want.c) as f64);
    let (i, x, k) = tuple_maker((5, 1.5))(3, 2.0, 4, 0.25);
    check("tuple result", i as f64 + x + k as f64, 12.0 + 3.25 + 3000.0);

    // register pressure: many values live across calls of closures in a loop
    let add = |a: i64, b: i64| a + b + 1;
    let addf = |a: f64, b: i64| a * 0.5 + b as f64;
    var s0 = 0;
    var s1 = 1;
    var s2 = 2;
    var s3 = 3;
    var s4 = 4;
    var s5 = 5;
    var s6 = 6;
    var s7 = 7;
    var t0 = 0;
    var t1 = 1;
    var t2 = 2;
    var t3 = 3;
    var t4 = 4;
    var t5 = 5;
    var t6 = 6;
    var t7 = 7;
    var f0 = 0.0;
    var f1 = 1.0;
    var g0 = 0.0;
    var g1 = 1.0;
    for j in 0..100 {
        s0 = add(s0, j) % 10007;
        s1 = add(s1, s0) % 10007;
        s2 = add(s2, s1) % 10007;
        s3 = add(s3, s2) % 10007;
        s4 = add(s4, s3) % 10007;
        s5 = add(s5, s4) % 10007;
        s6 = add(s6, s5) % 10007;
        s7 = add(s7, s6) % 10007;
        t0 = (t0 + j + 1) % 10007;
        t1 = (t1 + t0 + 1) % 10007;
        t2 = (t2 + t1 + 1) % 10007;
        t3 = (t3 + t2 + 1) % 10007;
        t4 = (t4 + t3 + 1) % 10007;
        t5 = (t5 + t4 + 1) % 10007;
        t6 = (t6 + t5 + 1) % 10007;
        t7 = (t7 + t6 + 1) % 10007;
        f0 = addf(f0, j);
        f1 = addf(f1, s7 % 7);
        g0 = g0 * 0.5 + j as f64;
        g1 = g1 * 0.5 + (t7 % 7) as f64;
    }
    check("pressure ints", (s0 + s1 + s2 + s3 + s4 + s5 + s6 + s7) as f64,
          (t0 + t1 + t2 + t3 + t4 + t5 + t6 + t7) as f64);
    check("pressure floats", f0 + f1, g0 + g1);
}
