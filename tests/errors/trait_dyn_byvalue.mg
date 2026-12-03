// error: `scaled` cannot be called through `*dyn S`: it takes `self` by value
trait S {
    fn area(self: *Self) f64;
    fn scaled(self: Self, k: f64) Self;
}
struct C { r: f64 }
impl S for C {
    fn area(self: *C) f64 { return 1.0; }
    fn scaled(self: C, k: f64) C { return self; }
}
fn main() {
    var c = C { r: 1.0 };
    let d: *dyn S = &c;
    let e = d.scaled(2.0);
}
