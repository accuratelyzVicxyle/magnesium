// error: cannot cast `T` to `i64`
fn f[T: Ord](a: T) i64 { return a as i64; }
fn main() {}
