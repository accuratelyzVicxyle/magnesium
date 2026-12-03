// error: enum `Shape` already has a variant named `Circle`
enum Shape { Circle(f64), Empty }
fn Shape.Circle(self: Shape) i64 { return 0; }
fn main() {}
