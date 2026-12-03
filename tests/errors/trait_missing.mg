// error: `Circle` does not implement `Shape`: missing method `area`
trait Shape {
    fn area(self: *Self) f64;
    fn name(self: *Self) *u8 { return "shape"; }
    fn perimeter(self: *Self) f64;
    fn scale(self: *Self, k: f64);
}
struct Circle { r: f64 }
struct Square { s: f64 }
impl Shape for Circle {
    fn scale(self: *Circle, k: f64) { self.r *= k; }
}
impl Shape for Square {
    fn area(self: *Square) f64 { return self.s * self.s; }
    fn scale(self: *Square, k: f64) { self.s *= k; }
}
fn main() {}
