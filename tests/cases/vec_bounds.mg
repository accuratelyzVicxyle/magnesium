// Bounds-checked loops under the vectorizer (src/vectorize.c): the checks are proven for the
// whole loop once, before the vector loop runs; when any of them could fail, the loop runs
// as written. Slices of different lengths, starts that are not 0, `a..b`, `a..=b`, `while`
// and for-each loops, an inner loop of a nest, and a last call whose check fails half-way:
// the panic must report the same index after the same stores. C reference:
// tests/ref/vec_bounds.c (outputs checked identical; the C version prints the panic line itself).

var data: [100]i64;
var other: [100]i64;
var bytes: [64]u8;

fn add_into(d: []i64, a: []i64, b: []i64, lo: i64, hi: i64) {
    for i in lo..hi { d[i] = a[i] + (b[i] ^ 3); }
}

fn scale_incl(d: []i64, k: i64, lo: i64, hi: i64) {
    for i in lo..=hi { d[i] = (d[i] ^ k) - 1; }
}

fn shift_while(d: []u8, a: []u8, n: i64) {
    var i = 0;
    while i < n { d[i] = a[i] ^ 85; i += 1; }
}

fn total(xs: []i64) i64 {
    var s = 0;
    for x in xs { s += x; }
    return s;
}

fn rows(m: []i64, w: i64, h: i64) {
    for r in 0..h {
        for c in 0..w { m[r * w + c] = m[r * w + c] + r; }
    }
}

fn show(label: []u8) {
    var s: i64 = 0;
    for i in 0..100 { s = s * 31 + data[i] + 7 * other[i]; }
    for i in 0..64 { s = s * 31 + bytes[i] as i64; }
    println(label, " ", s);
}

fn main() {
    for i in 0..100 { data[i] = i * i - 50; other[i] = 1000 - 3 * i; }
    for i in 0..64 { bytes[i] = (i * 37) as u8; }
    add_into(data[..], other[..], data[..], 0, 100);
    show("add");
    add_into(data[10..90], other[5..], data[..], 3, 77);
    show("add offset");
    for n in 0..20 { add_into(other[n..n + 30], data[..n + 30], other[..40], n % 4, 30 - n); }
    show("add short");
    scale_incl(data[1..], 3, 0, 98);
    scale_incl(other[..], -2, 5, 5);
    show("incl");
    shift_while(bytes[3..], bytes[..40], 37);
    show("while");
    println(total(data[..]), " ", total(other[17..53]), " ", total(data[..0]));
    rows(other[..], 9, 11);
    show("rows");
    // the check on `a` fails at i = 60: everything before must have happened, nothing after
    add_into(data[..], other[..60], data[..], 0, 100);
    show("not reached");
}
