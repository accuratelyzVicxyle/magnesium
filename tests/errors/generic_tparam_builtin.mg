// error: `i64` is a built-in type and cannot be the name of a type parameter (a method cannot be declared for one instance: write the struct's parameters, `fn S[T].name`)
struct Box[T] { v: T }
fn Box[i64].get(self: *Box[i64]) i64 { return self.v; }
fn main() { }
