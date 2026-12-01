// error: struct `Pair` has 2 type parameters, the method names 1
struct Pair[A, B] { a: A, b: B }
fn Pair[A].first(self: *Pair[A, A]) A { return self.a; }
fn main() { }
