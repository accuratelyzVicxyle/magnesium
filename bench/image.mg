// 8-bit image processing on a 1-megapixel grey image: lighten / darken blends, inversion,
// clamping, and an xor checksum.
const W = 1024;
const H = 1024;
const REPS = 700;

fn lighten(d: []u8, a: []u8, b: []u8) {
    for i in 0..d.len { var m = a[i]; let x = b[i]; if x > m { m = x; } d[i] = m; }
}

fn darken_invert(d: []u8, a: []u8) {
    for i in 0..d.len { var m = 255 - a[i]; let x = d[i]; if x < m { m = x; } d[i] = m; }
}

fn clamp(d: []u8, lo: u8, hi: u8) {
    for i in 0..d.len { var m = d[i]; if m < lo { m = lo; } if m > hi { m = hi; } d[i] = m; }
}

fn checksum(d: []u8) u64 {
    var s: u64 = 0;
    for x in d { s ^= x as u64; }
    return s;
}

fn main() {
    let n = W * H;
    let a: *u8 = alloc(n);
    let b: *u8 = alloc(n);
    let c: *u8 = alloc(n);
    defer { free(a); free(b); free(c); }
    for i in 0..n {
        a[i] = ((i % W) * 255 / W) as u8;
        b[i] = ((i / W) * 3 % 256) as u8;
        c[i] = 0;
    }
    var sum: u64 = 0;
    for r in 0..REPS {
        a[r] = r as u8;
        lighten(c[0..n], a[0..n], b[0..n]);
        darken_invert(c[0..n], b[0..n]);
        clamp(c[0..n], 16, 235);
        sum = sum * 31 + checksum(c[0..n]);
    }
    println(sum);
}
