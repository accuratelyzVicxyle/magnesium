// error: `Self` has no method `perimeter`: its bounds (`Shape`) have no function of that name
trait Shape {
    fn area(self: *Self) f64;
    fn half(self: *Self) f64 { return self.perimeter() / 2.0; }
}
fn main() {}
