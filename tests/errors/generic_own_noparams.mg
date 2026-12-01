// error: `make` cannot be called as a method: it has no parameters
struct S { n: i64 }
fn S.make[T]() T { var t: T; return t; }
fn main() { var s: S; let x = s.make(); }
