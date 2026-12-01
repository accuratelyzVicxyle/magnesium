// error: generic struct `Box` has no function `nwe`
struct Box[T] { v: T }
fn Box[T].new(v: T) Box[T] { return Box[T] { v: v }; }
fn main() { let b = Box.nwe(1); }
