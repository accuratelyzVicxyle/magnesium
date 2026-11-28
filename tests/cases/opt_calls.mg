// Optimizer stress test: register allocation across calls, early returns before a frame is set up,
// tail calls, stack arguments, values that must survive in memory.
// Every result is compared with the C reference in tests/ref/opt_calls.c.

struct Pair { a: i64, b: i64 }

var trace: i64;

fn show(name: *u8, v: i64) { println(name, " ", v); }

// Recursive, so it is never inlined: a call the optimizer cannot see through.
fn opaque(x: i64, depth: i64) i64 {
    if depth > 0 { return opaque(x, depth - 1); }
    trace = trace * 3 + x;
    return x * 3 + 1;
}

fn fopaque(x: f64, depth: i64) f64 {
    if depth > 0 { return fopaque(x, depth - 1); }
    return x * 0.5 + 1.0;
}

// Early return that needs no frame; the parameters are needed after the calls on the slow path.
fn early(n: i64, a: i64, b: i64, c: i64) i64 {
    if n < 0 { return a - b; }
    if n == 0 { return c; }
    let x = opaque(n, 1);
    let y = opaque(a + x, 0);
    return x + y * b + c + n * a;
}

// Eight integer and two float parameters: two integers arrive on the stack.
fn many(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64, x: f64, y: f64) i64 {
    if a == 0 { return g * 10 + h; }
    let t = opaque(g - h, 0);
    return a + b * 2 + c * 3 + d * 4 + e * 5 + f * 6 + g * 7 + h * 8 + t + ((x * y) as i64);
}

// Ten float parameters: two arrive on the stack.
fn fmany(a: f64, b: f64, c: f64, d: f64, e: f64, f: f64, g: f64, h: f64, i: f64, j: f64, k: i64) f64 {
    if k == 0 { return i - j; }
    let t = fopaque(a + j, 1);
    return a + b * 2.0 + c * 3.0 + d * 4.0 + e * 5.0 + f * 6.0 + g * 7.0 + h * 8.0 + i * 9.0 + j * 10.0 + t;
}

// More values live across calls than there are callee-saved registers.
fn pressure(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64) i64 {
    let p = a * 3 + 1;
    let q = b * 5 + 2;
    let r = c * 7 + 3;
    let s = d * 11 + 4;
    let t = e * 13 + 5;
    let u = f * 17 + 6;
    let v = a ^ f;
    let w = b ^ e;
    let k1 = opaque(p + q, 0);
    let k2 = opaque(r + s + k1, 1);
    let k3 = opaque(t + u + k2, 0);
    return p + q * 2 + r * 3 + s * 4 + t * 5 + u * 6 + v * 7 + w * 8 + k1 + k2 + k3 + a + b + c + d + e + f;
}

// Float values live across calls (there are no callee-saved float registers).
fn fpressure(x: f64, y: f64) f64 {
    let a = x * y;
    let b = x - y;
    let c = fopaque(a, 1);
    let d = fopaque(b + c, 0);
    return a * 2.0 + b * 3.0 + c * 5.0 + d * 7.0 + x + y;
}

// Tail calls: the result of the last call is returned unchanged.
fn is_even(n: i64) bool {
    if n == 0 { return true; }
    return is_odd(n - 1);
}
fn is_odd(n: i64) bool {
    if n == 0 { return false; }
    return is_even(n - 1);
}

fn sum_to(n: i64, acc: i64) i64 {
    if n == 0 { return acc; }
    return sum_to(n - 1, acc + n);
}

fn sum4(p: *i64) i64 { return opaque(p[0] + p[1] + p[2] + p[3], 0); }

// Not a tail call: the callee reads a local of this frame.
fn tail_local(n: i64) i64 {
    var buf: [4]i64 = [n, n * 2, n * 3, n * 4];
    return sum4(&buf);
}

fn twice(x: i64) i64 { return opaque(x, 0) * 2; }
fn via_pointer(f: fn(i64) i64, x: i64) i64 { return f(x + 1); }

fn make(a: i64, b: i64) Pair { return Pair { a: a + b, b: a - b }; }
fn flip(p: Pair) Pair { return Pair { a: p.b, b: p.a }; }
fn pair_sum(p: *Pair) i64 { return opaque(p.a * 10 + p.b, 0); }

fn pairs(x: i64) i64 {
    var p = make(x, 3);
    let q = flip(p);
    p.a += pair_sum(&q);
    return p.a * 100 + p.b + q.a;
}

// Constants and addresses that stay needed across calls inside a loop.
fn constants(n: i64) i64 {
    var s: u64 = 0;
    for i in 0..n {
        s = (s ^ 0x9e3779b97f4a7c15) * 0xff51afd7ed558ccd;
        s += opaque(i, 0) as u64;
        s ^= 0x9e3779b97f4a7c15 >> 3;
    }
    return (s >> 8) as i64;
}

fn ackermann(m: i64, n: i64) i64 {
    if m == 0 { return n + 1; }
    if n == 0 { return ackermann(m - 1, 1); }
    return ackermann(m - 1, ackermann(m, n - 1));
}

fn hanoi(n: i64, from: i64, to: i64, via: i64) i64 {
    if n == 0 { return 0; }
    let a = hanoi(n - 1, from, via, to);
    trace = trace * 5 + from * 3 + to;
    return a + 1 + hanoi(n - 1, via, to, from);
}

fn main() {
    show("early neg", early(-1, 10, 3, 5));
    show("early zero", early(0, 10, 3, 5));
    show("early", early(4, 10, 3, 5));
    show("many fast", many(0, 2, 3, 4, 5, 6, 7, 8, 1.5, 2.5));
    show("many", many(1, 2, 3, 4, 5, 6, 7, 8, 1.5, 2.5));
    show("fmany fast", (fmany(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.5, 10.25, 0) * 100.0) as i64);
    show("fmany", (fmany(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.5, 10.25, 1) * 100.0) as i64);
    show("pressure", pressure(1, 2, 3, 4, 5, 6));
    show("pressure 2", pressure(-7, 11, -13, 17, -19, 23));
    show("fpressure", (fpressure(3.5, -1.25) * 1000.0) as i64);
    var parity = 0;
    if is_even(10000) { parity += 1; }
    if is_odd(7777) { parity += 2; }
    if is_even(3) { parity += 4; }
    show("parity", parity);
    show("sum_to", sum_to(20000, 0));
    show("tail_local", tail_local(7));
    show("via_pointer", via_pointer(twice, 20));
    show("pairs", pairs(9));
    show("constants", constants(50));
    show("ackermann", ackermann(2, 3));
    show("hanoi", hanoi(10, 1, 3, 2));
    show("trace", trace);
}
