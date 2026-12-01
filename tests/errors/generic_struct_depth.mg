// error: generic instantiation is nested more than 64 levels deep
struct S[T] { inner: S[[1]T] }
fn main() { var s: S[i64]; }
