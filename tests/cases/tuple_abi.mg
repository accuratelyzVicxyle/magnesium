// Tuples passed and returned by value through several calls: mixed element types, small and
// large tuples, many arguments (stack arguments), floats, tuples inside structs and sum types.
import "std/option";

struct S { id: i32, t: (u8, f32, i64) }

fn mk3(a: u8, b: f32, c: i64) (u8, f32, i64) { return (a, b, c); }
fn pass3(t: (u8, f32, i64)) (u8, f32, i64) { return t; }
fn bump3(t: (u8, f32, i64), k: i64) (u8, f32, i64) { return (t.0 + 1, t.1 * 2.0, t.2 + k); }

fn small(a: u8, b: u8) (u8, u8) { return (b, a); }
fn floats(x: f64, y: f32) (f32, f64) { return (y + 1.0, x * 2.0); }

fn big(n: i64) ((i64, i64, i64), (f64, f64), [4]u16, *u8) {
    return ((n, n * 2, n * 3), (n as f64 / 2.0, 0.25), [1, 2, 3, n as u16], "big");
}

fn sum_big(b: ((i64, i64, i64), (f64, f64), [4]u16, *u8)) f64 {
    let ((x, y, z), (f, g), arr, _) = b;
    return (x + y + z) as f64 + f + g + (arr[0] + arr[3]) as f64;
}

// many arguments: tuples among integer and float parameters, past the argument registers
fn many(a: i64, t1: (i64, i64), b: f64, t2: (f32, u8), c: i64, d: i64, e: i64, f: i64, g: i64, h: i64,
        x1: f64, x2: f64, x3: f64, x4: f64, x5: f64, x6: f64, x7: f64, x8: f64, t3: (i64, f64)) (i64, f64) {
    let ints = a + t1.0 + t1.1 + (t2.1 as i64) + c + d + e + f + g + h + t3.0;
    let fl = b + (t2.0 as f64) + x1 + x2 + x3 + x4 + x5 + x6 + x7 + x8 + t3.1;
    return (ints, fl);
}

fn wrap(t: (u8, f32, i64)) S { return S { id: 7, t: t }; }
fn unwrap(s: S) (u8, f32, i64) { return s.t; }
fn opt(t: (i64, *u8)) Option[(i64, *u8)] { return Option.Some(t); }

fn main() {
    let t = bump3(pass3(pass3(mk3(1, 1.5, 100))), 5);
    println(t.0, " ", t.1, " ", t.2);
    let u = unwrap(wrap(bump3(t, 1)));
    println(u.0, " ", u.1, " ", u.2);
    let s = small(3, 4);
    let s2 = small(s.0, s.1);
    println(s.0, s.1, " ", s2.0, s2.1);
    let (fa, fb) = floats(1.25, 2.5);
    println(fa, " ", fb);
    let b = big(10);
    println(sum_big(b), " ", sum_big(big(4)), " ", b.3);
    let (ints, fl) = many(1, (2, 3), 0.5, (0.25, 4), 5, 6, 7, 8, 9, 10, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0,
                          (11, 0.125));
    println(ints, " ", fl);
    if opt((5, "five")) is Some((n, name)) { println(n, " ", name); }
    // a chain of calls with the results used as arguments directly
    let chained = many(1, (small(1, 2).0 as i64, small(5, 6).1 as i64), 0.0, (floats(0.5, 0.5).0, 9), 0, 0, 0, 0, 0, 0,
                       0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, (mk3(1, 1.0, 40).2, floats(2.0, 0.0).1));
    println(chained.0, " ", chained.1);
}
