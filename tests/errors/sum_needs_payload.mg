// error: variant `Shape.Circle` needs its payload: `Shape.Circle(...)`
enum Shape { Circle(f64), Empty }
fn main() { let s = Shape.Circle; }
