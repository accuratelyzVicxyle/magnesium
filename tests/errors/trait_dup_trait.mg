// error: trait `T` is already defined
trait T { fn f(self: *Self); }
trait T { fn g(self: *Self); }
fn main() {}
