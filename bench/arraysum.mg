// Summing an i64 array again and again (for-each over a slice).
const N = 8192;
const REPS = 500000;

fn total(xs: []i64) i64 {
    var s = 0;
    for x in xs { s += x; }
    return s;
}

fn main() {
    let a: *i64 = alloc(N * sizeof(i64));
    defer free(a);
    for i in 0..N { a[i] = (i * 2654435761) % 1000003 - 500000; }
    var acc = 0;
    for r in 0..REPS {
        a[(r * 7) % N] += r;
        acc ^= total(a[0..N]) + r;
    }
    println(acc);
}
