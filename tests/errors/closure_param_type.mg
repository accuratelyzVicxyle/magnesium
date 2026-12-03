// error: parameter `a` has type `f64` here, but `|i64| i64` expects `i64`
fn main() { let f: |i64| i64 = |a: f64| 1; }
