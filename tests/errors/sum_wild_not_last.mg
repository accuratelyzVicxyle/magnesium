// error: the `_` arm must come last
enum Shape { Circle(f64), Empty }
fn main() { let s = Shape.Empty; match s { _ => {} Shape.Empty => {} } }
