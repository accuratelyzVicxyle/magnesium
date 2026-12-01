// error: struct `Box` already has a field named `v`
struct Box[T] { v: T }
fn Box[T].v(self: *Box[T]) T { return self.v; }
fn main() { }
