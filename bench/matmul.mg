// Dense matrix multiplication: pointer indexing in a triple loop.
const N = 900;

fn fill(m: *f64, seed: f64) {
    for i in 0..N {
        for j in 0..N {
            m[i * N + j] = seed * ((i * 7 + j * 13) % 100) as f64 / 100.0;
        }
    }
}

fn multiply(a: *f64, b: *f64, c: *f64) {
    for i in 0..N {
        for k in 0..N {
            let aik = a[i * N + k];
            for j in 0..N {
                c[i * N + j] += aik * b[k * N + j];
            }
        }
    }
}

fn main() {
    let bytes = N * N * sizeof(f64);
    let a: *f64 = alloc(bytes);
    let b: *f64 = alloc(bytes);
    let c: *f64 = alloc_zeroed(bytes);
    defer { free(a); free(b); free(c); }
    fill(a, 1.0);
    fill(b, 2.0);
    multiply(a, b, c);
    var trace = 0.0;
    for i in 0..N { trace += c[i * N + i]; }
    print_fixed(trace, 6);
    println("");
}
