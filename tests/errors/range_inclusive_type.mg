// error: type mismatch in range bound: expected `i64`, found `f64`
fn main() { let a = 1; for i in a..=2.5 { } }
