// error: a function in a trait cannot have type parameters of its own
trait T { fn f[U](self: *Self, u: U); }
fn main() {}
