// error: `P` is a type, not a trait
struct P { x: i64 }
fn f[T: P](x: T) {}
fn main() {}
