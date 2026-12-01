// Memory dependences under the vectorizer (src/vectorize.c). Loops that read what an earlier
// iteration wrote (p[i + 1] = p[i] ...) must keep their order; loops that read ahead
// (p[i] = p[i + 1] ...) may run 16 bytes at a time. With two pointers into the same array the
// distance is only known at run time: every distance from -20 to 20 elements is tried, for
// loads before and after the store, and for two stores. C reference: tests/ref/vec_alias.c.

var buf: [128]i32;
var bb: [128]u8;
var h: u64 = 1469598103934665603;

fn reset() {
    for i in 0..128 { buf[i] = (i * 7919 % 1000) as i32 - 500; bb[i] = (i * 31 + 5) as u8; }
}
fn mix() {
    for i in 0..128 { h = (h ^ buf[i] as u64) * 1099511628211; h = (h ^ bb[i] as u64) * 1099511628211; }
}

// constant distances, one array
fn behind1(p: *i32, n: i64) { for i in 0..n { p[i + 1] = p[i] + 3; } }
fn behind3(p: *i32, n: i64) { for i in 0..n { p[i + 3] = p[i] * 2; } }
fn behind4(p: *i32, n: i64) { for i in 0..n { p[i + 4] = p[i] - 1; } }
fn behind8(p: *i32, n: i64) { for i in 0..n { p[i + 8] = p[i] ^ 5; } }
fn ahead1(p: *i32, n: i64) { for i in 0..n { p[i] = p[i + 1] + 3; } }
fn ahead5(p: *i32, n: i64) { for i in 0..n { p[i] = p[i + 5] - p[i]; } }
fn bytes_behind(p: *u8, n: i64) { for i in 1..n { p[i] = p[i - 1] + 1; } }
fn bytes_behind16(p: *u8, n: i64) { for i in 16..n { p[i] = p[i - 16] ^ p[i]; } }
fn two_stores(p: *i32, n: i64) { for i in 0..n { p[i] = 1; p[i + 2] = 2; } }

// distances known only at run time
fn load_first(d: *i32, a: *i32, n: i64) { for i in 0..n { d[i] = a[i] * 3 + 1; } }
fn store_first(d: *i32, a: *i32, b: *i32, n: i64) { for i in 0..n { d[i] = b[i] + 1; a[i] = a[i] - d[i]; } }
fn store_twice(d: *u8, e: *u8, n: i64) { for i in 0..n { d[i] = 9; e[i] = d[i] + 1; } }

fn main() {
    reset(); behind1(&buf[2], 70); mix();
    reset(); behind3(&buf[2], 70); mix();
    reset(); behind4(&buf[2], 70); mix();
    reset(); behind8(&buf[2], 70); mix();
    reset(); ahead1(&buf[2], 70); mix();
    reset(); ahead5(&buf[2], 70); mix();
    reset(); bytes_behind(&bb[3], 90); mix();
    reset(); bytes_behind16(&bb[3], 90); mix();
    reset(); two_stores(&buf[1], 71); mix();
    println("constant distances: ", h);
    for d in -20..=20 {
        reset(); load_first(&buf[40], &buf[40 + d], 37); mix();
        reset(); store_first(&buf[40], &buf[40 + d], &buf[30], 41); mix();
        reset(); store_first(&buf[40], &buf[50], &buf[40 + d], 41); mix();
        reset(); store_twice(&bb[40], &bb[40 + d], 45); mix();
        if d % 5 == 0 { println("distance ", d, ": ", h); }
    }
}
