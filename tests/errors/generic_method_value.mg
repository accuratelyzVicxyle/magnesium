// error: generic method `Box[i64].map` cannot be used as a value
struct Box[T] { v: T }
fn Box[T].map[U](self: *Box[T], f: fn(T) U) Box[U] { return Box[U] { v: f(self.v) }; }
fn main() { let f = Box[i64].map; }
