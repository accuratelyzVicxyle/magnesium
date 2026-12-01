// error: generic struct `Pair` needs type arguments: `Pair[...] { ... }`
struct Pair[A, B] { a: A, b: B }
fn main() { let p = Pair { a: 1, b: 2 }; }
