// Integer dot products: i32 vectors, wrapping i32 sums (the multiply is the costly part).
const N = 4096;
const REPS = 500000;

fn dot(a: []i32, b: []i32) i32 {
    var s: i32 = 0;
    for i in 0..a.len { s += a[i] * b[i]; }
    return s;
}

fn main() {
    let a: *i32 = alloc(N * sizeof(i32));
    let b: *i32 = alloc(N * sizeof(i32));
    defer { free(a); free(b); }
    var seed: u32 = 12345;
    for i in 0..N {
        seed = seed * 1103515245 + 12345;
        a[i] = (seed >> 16) as i32 - 16384;
        seed = seed * 1103515245 + 12345;
        b[i] = (seed >> 16) as i32 - 16384;
    }
    var total: i64 = 0;
    for r in 0..REPS {
        a[r % N] += 1;
        total += dot(a[0..N], b[0..N]) as i64;
    }
    println(total);
}
