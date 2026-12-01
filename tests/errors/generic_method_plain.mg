// error: methods of the generic struct `Box` are declared as `fn Box[T].get(...)`
struct Box[T] { v: T }
fn Box.get(self: *Box[i64]) i64 { return self.v; }
fn main() { }
