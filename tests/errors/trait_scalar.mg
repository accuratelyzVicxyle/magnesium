// error: `Scalar` cannot be implemented: the compiler implements it for the built-in scalar types
struct P { x: i64 }
impl Scalar for P {}
fn main() {}
