// error: `same` cannot be called through `*dyn S`: `Self` appears in its signature besides the receiver
trait S { fn same(self: *Self, other: *Self) bool; }
fn f(d: *dyn S) bool { return d.same(d); }
fn main() {}
