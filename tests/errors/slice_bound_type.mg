// error: slice bounds must be integers, found `f64`
fn main() { var a: [4]i64; let s = a[0..1.5]; }
