// error: type mismatch in initializer: expected `T`, found `i64`
fn f[T: Display](a: T) { let z: T = 0; }
fn main() {}
