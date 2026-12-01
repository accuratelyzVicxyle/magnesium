// The vectorizer (src/vectorize.c) on reductions: integer sums (wrapping at the accumulator's
// width), & | ^, min and max, a dot product, a reduction next to a map; and loops it must
// leave alone: floating-point sums (reordering would change the rounding) and sums of narrow
// values into a wider accumulator. Every length 0..40 and three start offsets.
// C reference: tests/ref/vec_reduce.c (outputs checked identical).

var seed: u64 = 2463534242;
fn rnd() u64 { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed; }

var h: u64 = 1469598103934665603;
fn mixv(v: u64) { h = (h ^ v) * 1099511628211; }

var a64: [64]i64; var b64: [64]i64;
var a32: [64]i32; var b32: [64]i32; var c32: [64]i32;
var a16: [64]i16; var u16s: [64]u16;
var a8: [64]u8; var s8: [64]i8;
var f64s: [64]f64; var u64s: [64]u64;

fn refill() {
    for i in 0..64 {
        a64[i] = rnd() as i64; b64[i] = (rnd() % 1000) as i64 - 500;
        a32[i] = rnd() as i32; b32[i] = rnd() as i32; c32[i] = 0;
        a16[i] = rnd() as i16; u16s[i] = rnd() as u16;
        a8[i] = rnd() as u8; s8[i] = rnd() as i8;
        f64s[i] = ((rnd() % 2001) as f64 - 1000.0) / 3.0;
        u64s[i] = rnd();
    }
}

fn sum_i64(xs: []i64) i64 { var s = 0; for x in xs { s += x; } return s; }
fn diff_i64(a: *i64, b: *i64, n: i64) i64 { var s: i64 = 77; for i in 0..n { s -= a[i] - b[i]; } return s; }
fn sum_i32(a: *i32, n: i64) i32 { var s: i32 = 5; for i in 0..n { s += a[i]; } return s; }
fn dot_i32(a: *i32, b: *i32, n: i64) i32 { var s: i32 = 0; for i in 0..n { s += a[i] * b[i]; } return s; }
fn sum_u8(a: *u8, n: i64) u8 { var s: u8 = 0; for i in 0..n { s += a[i]; } return s; }
fn xor_u64(a: *u64, n: i64) u64 { var s: u64 = 1; for i in 0..n { s ^= a[i]; } return s; }
fn or_u16(a: *u16, n: i64) u16 { var s: u16 = 0; for i in 0..n { s |= a[i]; } return s; }
fn and_i32(a: *i32, n: i64) i32 { var s: i32 = -1; for i in 0..n { s &= a[i] | 65536; } return s; }
fn xor_i8_wide(a: *i8, n: i64) i64 { var s: i64 = 0; for i in 0..n { s ^= a[i] as i64; } return s; }
fn min_i32(a: *i32, n: i64) i32 { var m: i32 = 2147483647; for i in 0..n { if a[i] < m { m = a[i]; } } return m; }
fn max_u8(a: *u8, n: i64) u8 { var m: u8 = 3; for i in 0..n { if a[i] > m { m = a[i]; } } return m; }
fn min_i16(a: *i16, n: i64) i16 { var m: i16 = 0; for i in 0..n { if a[i] <= m { m = a[i]; } } return m; }
fn max_i8(a: *i8, n: i64) i8 { var m: i8 = -128; for i in 0..n { if a[i] > m { m = a[i]; } } return m; }
fn max_i64(a: *i64, n: i64) i64 { var m: i64 = 0; for i in 0..n { if a[i] > m { m = a[i]; } } return m; }
fn map_and_sum(c: *i32, a: *i32, n: i64) i32 { var s: i32 = 0; for i in 0..n { c[i] = a[i] + 1; s += a[i]; } return s; }
fn sum_f64(a: *f64, n: i64) f64 { var s = 0.0; for i in 0..n { s += a[i]; } return s; }
fn sum_i32_wide(a: *i32, n: i64) i64 { var s: i64 = 0; for i in 0..n { s += a[i] as i64; } return s; }

fn main() {
    for n in 0..=40 {
        for o in 0..3 {
            refill();
            mixv(sum_i64(a64[o..o + n]) as u64);
            mixv(diff_i64(&a64[o], &b64[0], n) as u64);
            mixv(sum_i32(&a32[o], n) as u64);
            mixv(dot_i32(&a32[0], &b32[o], n) as u64);
            mixv(sum_u8(&a8[o], n) as u64);
            mixv(xor_u64(&u64s[o], n));
            mixv(or_u16(&u16s[o], n) as u64);
            mixv(and_i32(&b32[o], n) as u64);
            mixv(xor_i8_wide(&s8[o], n) as u64);
            mixv(min_i32(&a32[o], n) as u64);
            mixv(max_u8(&a8[o], n) as u64);
            mixv(min_i16(&a16[o], n) as u64);
            mixv(max_i8(&s8[o], n) as u64);
            mixv(max_i64(&b64[o], n) as u64);
            mixv(map_and_sum(&c32[o], &a32[0], n) as u64);
            for i in 0..64 { mixv(c32[i] as u64); }
            let f = sum_f64(&f64s[o], n);
            mixv((&f as *u64)[0]);
            mixv(sum_i32_wide(&a32[o], n) as u64);
        }
        if n % 8 == 0 { println("n = ", n, ": ", h); }
    }
    println(h);
    println(dot_i32(&a32[0], &b32[0], 40), " ", min_i16(&a16[0], 40), " ", max_u8(&a8[0], 40), " ", sum_u8(&a8[0], 40));
}
