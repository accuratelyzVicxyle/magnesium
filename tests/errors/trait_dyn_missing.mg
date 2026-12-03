// error: type mismatch in initializer: expected `*dyn S`, found `*C`: `C` does not implement `S`
trait S { fn area(self: *Self) f64; }
struct C { r: f64 }
fn main() {
    var c = C { r: 1.0 };
    let d: *dyn S = &c;
}
