// An element-wise f32 formula over arrays (a graphics- or audio-style map).
const N = 16384;
const REPS = 120000;

fn shade(out: *f32, x: *f32, y: *f32, gain: f32, n: i64) {
    for i in 0..n { out[i] = (x[i] * gain - y[i]) * (x[i] + 0.5) / 4.0; }
}

fn main() {
    let x: *f32 = alloc(N * sizeof(f32));
    let y: *f32 = alloc(N * sizeof(f32));
    let o: *f32 = alloc(N * sizeof(f32));
    defer { free(x); free(y); free(o); }
    for i in 0..N { x[i] = (i % 101) as f32 / 101.0; y[i] = (i % 37) as f32 / 74.0; }
    var s = 0.0;
    for r in 0..REPS {
        shade(o, x, y, 1.0 + (r % 3) as f32, N);
        s += o[r % N] as f64;
    }
    print_fixed(s, 4);
    println("");
}
