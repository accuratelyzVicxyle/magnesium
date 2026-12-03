// error: `unit` cannot be called through `*dyn S`: it has no receiver `self: *Self`
trait S { fn unit() Self; }
fn f(d: *dyn S) { d.unit(); }
fn main() {}
