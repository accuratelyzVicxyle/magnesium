// y = a*x + y over f64 arrays (BLAS daxpy), many passes: a vectorizer's first target.
const N = 4000;
const REPS = 480000;

fn axpy(y: *f64, x: *f64, a: f64, n: i64) {
    for i in 0..n { y[i] = y[i] + a * x[i]; }
}

fn main() {
    let x: *f64 = alloc(N * sizeof(f64));
    let y: *f64 = alloc(N * sizeof(f64));
    defer { free(x); free(y); }
    for i in 0..N { x[i] = (i % 17) as f64 * 0.25; y[i] = (i % 5) as f64; }
    for r in 0..REPS {
        let a = if_odd(r);
        axpy(y, x, a, N);
    }
    var s = 0.0;
    for i in 0..N { s += y[i]; }
    print_fixed(s, 3);
    println("");
}

fn if_odd(r: i64) f64 {
    if r % 2 == 1 { return -0.5; }
    return 0.5000001;
}
