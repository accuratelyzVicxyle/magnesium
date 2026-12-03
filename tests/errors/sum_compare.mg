// error: operator `==` cannot be applied to `Shape` and `Shape`: `Shape` does not implement `Eq`
enum Shape { Circle(f64), Empty }
fn main() { let a = Shape.Empty; let b = Shape.Empty; if a == b {} }
