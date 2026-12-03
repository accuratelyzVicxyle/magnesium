// error: variant `Shape.Empty` has no payload: write `Shape.Empty` without parentheses
enum Shape { Circle(f64), Empty }
fn main() { let s = Shape.Empty(); }
