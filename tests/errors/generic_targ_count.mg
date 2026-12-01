// error: `Pair` takes 2 type arguments, found 1
struct Pair[A, B] { a: A, b: B }
fn main() { var p: Pair[i64]; }
