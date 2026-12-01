// error: type mismatch in argument: expected `i64`, found `bool`
fn max[T](a: T, b: T) T { return a; }
fn main() { let x: i64 = 3; let m = max(x, true); }
