// error: a struct literal in a condition or loop header needs parentheses: `(Pair[...] { ... })`
struct Pair[A, B] { a: A, b: B }
fn main() { if Pair[i64, i64] { a: 1, b: 2 }.a == 1 { } }
