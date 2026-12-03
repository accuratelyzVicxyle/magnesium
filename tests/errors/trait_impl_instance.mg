// error: an impl covers every instance of a generic type: write `impl Eq for Pair[...]` with parameter names
struct Pair[A, B] { a: A, b: B }
type P = Pair[i64, i64];
impl Eq for P {}
fn main() {}
