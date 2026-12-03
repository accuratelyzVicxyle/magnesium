// error: enum `Opt` has 1 type parameter, the method names 2
enum Opt[T] { No, Yes(T) }
fn Opt[T, U].get(self: Opt[T]) T { return 0; }
fn main() {}
