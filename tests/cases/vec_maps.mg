// The vectorizer (src/vectorize.c) on element-wise loops: maps, fills and copies for every
// element type, every length from 0 to 40 (whole vectors plus each remainder), unaligned
// starts, and arguments that overlap at small distances in both directions. The results are
// hashed byte by byte. C reference: tests/ref/vec_maps.c (outputs checked identical).

var seed: u64 = 88172645463325252;
fn rnd() u64 { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed; }

var h: u64 = 1469598103934665603;
fn mix(p: *u8, n: i64) { for i in 0..n { h = (h ^ p[i] as u64) * 1099511628211; } }

var af64: [64]f64; var bf64: [64]f64; var cf64: [64]f64;
var af32: [64]f32; var bf32: [64]f32; var cf32: [64]f32;
var ai64: [64]i64; var bi64: [64]i64; var ci64: [64]i64;
var ai32: [64]i32; var bi32: [64]i32; var ci32: [64]i32;
var au32: [64]u32; var cu32: [64]u32;
var ai16: [64]i16; var bi16: [64]i16; var ci16: [64]i16;
var au16: [64]u16; var cu16: [64]u16;
var ai8: [64]i8; var ci8: [64]i8;
var au8: [64]u8; var bu8: [64]u8; var cu8: [64]u8;

fn refill() {
    for i in 0..64 {
        af64[i] = ((rnd() % 2001) as f64 - 1000.0) / 8.0;
        bf64[i] = ((rnd() % 2001) as f64 - 1000.0) / 16.0;
        cf64[i] = 0.5;
        af32[i] = ((rnd() % 2001) as f32 - 1000.0) / 8.0;
        bf32[i] = ((rnd() % 2001) as f32 - 1000.0) / 4.0;
        cf32[i] = 0.25;
        ai64[i] = rnd() as i64; bi64[i] = rnd() as i64; ci64[i] = 3;
        ai32[i] = rnd() as i32; bi32[i] = rnd() as i32; ci32[i] = 3;
        au32[i] = rnd() as u32; cu32[i] = 5;
        ai16[i] = rnd() as i16; bi16[i] = rnd() as i16; ci16[i] = 3;
        au16[i] = rnd() as u16; cu16[i] = 9;
        ai8[i] = rnd() as i8; ci8[i] = 1;
        au8[i] = rnd() as u8; bu8[i] = rnd() as u8; cu8[i] = 2;
    }
}

fn mix_all() {
    mix(&af64[0] as *u8, 512); mix(&bf64[0] as *u8, 512); mix(&cf64[0] as *u8, 512);
    mix(&af32[0] as *u8, 256); mix(&bf32[0] as *u8, 256); mix(&cf32[0] as *u8, 256);
    mix(&ai64[0] as *u8, 512); mix(&ci64[0] as *u8, 512);
    mix(&ai32[0] as *u8, 256); mix(&ci32[0] as *u8, 256); mix(&cu32[0] as *u8, 256);
    mix(&ai16[0] as *u8, 128); mix(&ci16[0] as *u8, 128); mix(&cu16[0] as *u8, 128);
    mix(&ci8[0] as *u8, 64); mix(&au8[0] as *u8, 64); mix(&cu8[0] as *u8, 64);
}

fn add_f64(c: *f64, a: *f64, b: *f64, n: i64) { for i in 0..n { c[i] = a[i] + b[i]; } }
fn axpy_f64(y: *f64, x: *f64, k: f64, n: i64) { for i in 0..n { y[i] = y[i] + k * x[i]; } }
fn neg_f64(c: *f64, a: *f64, n: i64) { for i in 0..n { c[i] = -a[i] / 3.0; } }
fn poly_f32(c: *f32, a: *f32, b: *f32, n: i64) { for i in 0..n { c[i] = (a[i] * 0.5 - b[i]) * a[i] / 4.0; } }
fn copy_f32(c: *f32, a: *f32, n: i64) { for i in 0..n { c[i] = a[i]; } }
fn ops_i64(c: *i64, a: *i64, b: *i64, n: i64) { for i in 0..n { c[i] = ((a[i] + b[i]) ^ (a[i] - 7)) | (b[i] << 3); } }
fn fill_i64(c: *i64, k: i64, n: i64) { for i in 0..n { c[i] = k; } }
fn mul_i32(c: *i32, a: *i32, b: *i32, n: i64) { for i in 0..n { c[i] = a[i] * b[i] + (a[i] >> 3) - ~b[i]; } }
fn minmax_i32(c: *i32, a: *i32, b: *i32, n: i64) {
    for i in 0..n { var m = a[i]; if b[i] < m { m = b[i]; } if m < -1000 { m = -1000; } c[i] = m; }
}
fn rot_u32(c: *u32, a: *u32, n: i64) { for i in 0..n { c[i] = (a[i] >> 5) | (a[i] << 27); } }
fn ops_i16(c: *i16, a: *i16, b: *i16, n: i64) { for i in 0..n { c[i] = a[i] * b[i] - (a[i] >> 2) + (b[i] << 1); } }
fn max_i16(c: *i16, a: *i16, b: *i16, n: i64) { for i in 0..n { var m = a[i]; if b[i] > m { m = b[i]; } c[i] = m; } }
fn shr_u16(c: *u16, a: *u16, n: i64) { for i in 0..n { c[i] = (a[i] >> 3) ^ 4660; } }
fn clamp_i8(c: *i8, a: *i8, n: i64) { for i in 0..n { var m = a[i]; if m > 50 { m = 50; } if m < -20 { m = -20; } c[i] = m; } }
fn blend_u8(c: *u8, a: *u8, b: *u8, n: i64) { for i in 0..n { var m = a[i]; if b[i] > m { m = b[i]; } c[i] = (m - b[i]) ^ (a[i] + 90); } }
fn invert_u8(c: *u8, n: i64) { for i in 0..n { c[i] = 255 - c[i]; } }
fn fill_u8(c: *u8, n: i64) { for i in 0..n { c[i] = 7; } }

fn main() {
    for n in 0..=40 {
        for s in 0..3 {
            refill();
            add_f64(&cf64[s], &af64[s + 1], &bf64[0], n);
            axpy_f64(&bf64[s], &af64[0], 1.5, n);
            neg_f64(&af64[0], &bf64[s], n);
            poly_f32(&cf32[s], &af32[0], &bf32[s + 2], n);
            copy_f32(&bf32[1], &af32[s], n);
            ops_i64(&ci64[s], &ai64[0], &bi64[s], n);
            fill_i64(&ai64[s], -5, n);
            mul_i32(&ci32[s], &ai32[1], &bi32[s], n);
            minmax_i32(&ai32[s], &bi32[0], &ci32[s], n);
            rot_u32(&cu32[s], &au32[0], n);
            ops_i16(&ci16[s], &ai16[s], &bi16[0], n);
            max_i16(&ai16[0], &bi16[s], &ci16[1], n);
            shr_u16(&cu16[s], &au16[0], n);
            clamp_i8(&ci8[s], &ai8[0], n);
            blend_u8(&cu8[s], &au8[0], &bu8[s], n);
            invert_u8(&au8[s], n);
            fill_u8(&bu8[s], n);
            mix_all();
        }
        if n % 10 == 0 { println("n = ", n, ": ", h); }
    }
    // overlapping arguments: the destination ahead of / behind the source by 0 to 9 elements
    for d in 0..10 {
        refill();
        add_f64(&af64[10 + d], &af64[10], &bf64[0], 37);
        add_f64(&bf64[10], &bf64[10 + d], &cf64[0], 37);
        copy_f32(&af32[10 + d], &af32[10], 33);
        copy_f32(&bf32[10], &bf32[10 + d], 33);
        mul_i32(&ai32[10 + d], &ai32[10], &bi32[0], 35);
        ops_i16(&ai16[10], &ai16[10 + d], &bi16[10 + d], 40);
        blend_u8(&au8[10 + d], &au8[10], &au8[11], 41);
        blend_u8(&bu8[10], &bu8[10 + d], &bu8[9 + d], 41);
        mix_all();
        println("overlap ", d, ": ", h);
    }
}
