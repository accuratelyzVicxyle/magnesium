// A module with a trait, two impls and a generic function with a bound (tests/cases/trait_basic.mg).
trait Shape {
    fn area(self: *Self) f64;
    fn perimeter(self: *Self) f64 { return 0.0; }
}

struct Rect { w: f64, h: f64 }
struct Circle { r: f64 }

impl Shape for Rect {
    fn area(self: *Rect) f64 { return self.w * self.h; }
    fn perimeter(self: *Rect) f64 { return 2.0 * (self.w + self.h); }
}
impl Shape for Circle { fn area(self: *Circle) f64 { return 3.0 * self.r * self.r; } }

fn total_area[A: Shape, B: Shape](a: *A, b: *B) f64 { return a.area() + b.area(); }
