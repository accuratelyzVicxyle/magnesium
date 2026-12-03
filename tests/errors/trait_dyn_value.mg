// error: type mismatch in argument: expected `*dyn S`, found `C` (a pointer to a type that implements `S` converts)
trait S { fn area(self: *Self) f64; }
struct C { r: f64 }
impl S for C { fn area(self: *C) f64 { return self.r; } }
fn f(d: *dyn S) {}
fn main() { f(C { r: 1.0 }); }
