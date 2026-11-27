// error: can reach its end without returning a value
fn f(x: i64) i64 { if x > 0 { return 1; } }
fn main() { f(1); }
