// error: `S` requires `T: Ord`, but `P` does not implement `Ord`
struct S[T: Ord] { a: T }
struct P { x: i64 }
fn main() { var s: S[P]; }
