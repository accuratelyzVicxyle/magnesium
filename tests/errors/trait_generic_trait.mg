// error: a trait cannot have type parameters
trait T[X] { fn f(self: *Self); }
fn main() {}
