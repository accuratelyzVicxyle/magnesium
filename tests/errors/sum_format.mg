// error: cannot format a value of type `Shape`: `Shape` does not implement `Display`
enum Shape { Circle(f64), Empty }
fn main() { printf("{}\n", Shape.Empty); }
