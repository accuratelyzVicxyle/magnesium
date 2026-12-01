// error: cannot infer the type parameter `T` of `make` from the arguments; give the type arguments: `make[...](...)`
fn make[T]() T { var t: T; return t; }
fn main() { let x = make(); }
