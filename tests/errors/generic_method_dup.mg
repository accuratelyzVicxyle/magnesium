// error: function `Box.get` is already defined
struct Box[T] { v: T }
fn Box[T].get(self: *Box[T]) T { return self.v; }
fn Box[U].get(self: *Box[U]) U { return self.v; }
fn main() { }
