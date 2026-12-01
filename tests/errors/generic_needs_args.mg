// error: generic type `Pair` needs type arguments: `Pair[...]`
struct Pair[A, B] { a: A, b: B }
fn main() { var p: Pair; }
