// error: type mismatch in return value: expected `i32`, found `f64`
fn f() i32 { return 1.5; }
fn main() { f(); }
