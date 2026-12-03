// error: `i64` is a built-in type and cannot be the name of a type parameter
struct Pair[A, B] { a: A, b: B }
impl Eq for Pair[i64, B] {}
fn main() {}
