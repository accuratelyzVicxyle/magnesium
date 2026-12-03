// error: `P` is not generic: write `impl Eq for P`
struct P { x: i64 }
impl Eq for P[T] {}
fn main() {}
