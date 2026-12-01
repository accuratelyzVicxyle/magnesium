// error: `Pair[i64, bool]` is a type, not a value
struct Pair[A, B] { a: A, b: B }
fn main() { let x = Pair[i64, bool]; }
