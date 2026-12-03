// error: variant `Shape.Circle` takes 1 value, found 2
enum Shape { Circle(f64), Empty }
fn main() { let s = Shape.Circle(1.0, 2.0); }
