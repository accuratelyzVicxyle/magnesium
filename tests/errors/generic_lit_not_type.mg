// error: expected a struct type before `{`
struct Pair[A, B] { a: A, b: B }
fn main() { let p = Pair[1, 2] { a: 1, b: 2 }; }
