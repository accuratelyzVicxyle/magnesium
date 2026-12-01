// error: type mismatch in return value: expected `bool`, found `i64`
fn same[T](x: T) bool { return x; }
fn main() { let b = same(3); }
