// error: cannot print a value of type `*dyn S`: only `*dyn Display` can be printed through its vtable
trait S { fn area(self: *Self) f64; }
fn f(d: *dyn S) { println(d); }
fn main() {}
