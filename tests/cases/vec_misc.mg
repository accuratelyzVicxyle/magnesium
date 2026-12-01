// More vectorizer cases (src/vectorize.c), each against tests/ref/vec_misc.c: sixteen lane
// values alive at once (vector registers spill to 16-byte slots), square roots and division
// of floats, a clamp whose bounds are parameters (checked at run time to fit the lanes; when
// they do not, the loop runs as written), loops inside a loop, a copy loop over a struct
// field (not contiguous: left alone), and a pointer computed from a value that changes before
// the loop runs (it must not be re-derived from the new value).

var h: u64 = 1469598103934665603;
fn mix(p: *u8, n: i64) { for i in 0..n { h = (h ^ p[i] as u64) * 1099511628211; } }

var m: [16][80]i32;
var out: [80]i32;
var fa: [80]f64; var fb: [80]f32;
var px: [80]u8; var wide: [80]u32;

struct P { x: i64, y: i64 }
var pts: [40]P;

fn pressure(o: *i32, n: i64, k: i32) {
    for i in 0..n {
        let a0 = m[0][i]; let a1 = m[1][i]; let a2 = m[2][i]; let a3 = m[3][i];
        let a4 = m[4][i]; let a5 = m[5][i]; let a6 = m[6][i]; let a7 = m[7][i];
        let a8 = m[8][i]; let a9 = m[9][i]; let a10 = m[10][i]; let a11 = m[11][i];
        let a12 = m[12][i]; let a13 = m[13][i]; let a14 = m[14][i]; let a15 = m[15][i];
        o[i] = (a0 * a15 + a1 * a14) ^ (a2 * a13 - a3 * a12) ^ (a4 * a11 + a5 * a10) ^ (a6 * a9 - a7 * a8) ^
               (a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8 + a9 + a10 + a11 + a12 + a13 + a14 + a15) * k;
    }
}
fn roots(a: *f64, b: *f32, n: i64) {
    for i in 0..n { a[i] = sqrt(a[i] * a[i] + 1.0) / 3.0; }
    for i in 0..n { b[i] = sqrt(b[i] * 0.5 + 2.0) - b[i] / 7.0; }
}
fn clamp(p: *u8, n: i64, lo: u8, hi: u8) {
    for i in 0..n { var v = p[i]; if v < lo { v = lo; } if v > hi { v = hi; } p[i] = v; }
}
fn cap(p: *u32, q: *u8, n: i64, top: u32) {
    for i in 0..n { var v = q[i] as u32; if v > top { v = top; } p[i] = v; }
}
fn grid(g: *i32, w: i64, hgt: i64) {
    for r in 0..hgt { for c in 0..w { g[r * w + c] = g[r * w + c] * 3 + r as i32; } }
}
fn shift_x(n: i64, d: i64) { for i in 0..n { pts[i].x = pts[i].x + d; } }
fn stale(n: i64) {
    var w: *i64 = undefined;
    for r in 0..3 {
        let p = w + 2;                    // from the previous round's w
        w = &pts[0].x + r * 8;
        if r > 0 { for i in 0..n { lane64[i] = p[i] + 1; } }
    }
}
var lane64: [40]i64;

fn main() {
    for r in 0..16 { for c in 0..80 { m[r][c] = (r * 1000 + c * 37) as i32 - 9000; } }
    for i in 0..80 { fa[i] = i as f64 - 40.5; fb[i] = i as f32 * 0.75; px[i] = (i * 13) as u8; }
    for i in 0..40 { pts[i] = P { x: i, y: -i }; }
    for n in [0, 1, 3, 4, 5, 8, 15, 33, 80] {
        pressure(&out[0], n, 7);
        mix(&out[0] as *u8, 320);
    }
    println("pressure ", h);
    roots(&fa[1], &fb[2], 75);
    mix(&fa[0] as *u8, 640); mix(&fb[0] as *u8, 320);
    println("roots ", h);
    clamp(&px[0], 80, 40, 200);
    mix(&px[0], 80);
    cap(&wide[0], &px[0], 80, 100);
    mix(&wide[0] as *u8, 320);
    cap(&wide[0], &px[0], 80, 1000);
    mix(&wide[0] as *u8, 320);
    cap(&wide[0], &px[0], 80, 4294967295);
    mix(&wide[0] as *u8, 320);
    println("clamp ", h);
    grid(&m[0][0], 37, 30);
    mix(&m[0][0] as *u8, 16 * 80 * 4);
    println("grid ", h);
    shift_x(40, 5);
    mix(&pts[0] as *u8, 640);
    println("struct ", h);
    stale(20);
    mix(&lane64[0] as *u8, 320);
    println("stale ", h);
}
