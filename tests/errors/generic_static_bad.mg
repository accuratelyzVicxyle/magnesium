// error: the type arguments of `Box` must be types
struct Box[T] { v: T }
fn Box[T].new() Box[T] { return Box[T] { }; }
fn main() { let b = Box[1].new(); }
