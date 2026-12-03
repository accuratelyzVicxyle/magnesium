// error: unknown type `Unknwn`
// (the signatures of a trait are checked where it is declared, also without impls)
trait T { fn f(self: *Self, x: Unknwn); }
fn main() {}
