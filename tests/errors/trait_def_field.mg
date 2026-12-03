// error: the type parameter `T` has no field `x`: only its bounds' functions apply to it
fn get[T: Eq](a: T) i64 { return a.x; }
fn main() {}
