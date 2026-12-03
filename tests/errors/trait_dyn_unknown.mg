// error: trait `S` has no function `perimeter`
trait S { fn area(self: *Self) f64; }
fn f(d: *dyn S) { d.perimeter(); }
fn main() {}
