// error: only a name or `_` can match a value of type `f64` here (to test its value, add a guard: `if ...`)
enum Shape { Circle(f64), Empty }
fn main() { let s = Shape.Empty; match s { Shape.Circle(1.0) => {} _ => {} } }
