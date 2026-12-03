// error: operator `<` cannot be applied to `*dyn S` (only `==` and `!=`)
trait S { fn area(self: *Self) f64; }
fn f(d: *dyn S, e: *dyn S) bool { return d < e; }
fn main() {}
