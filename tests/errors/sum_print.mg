// error: cannot print a value of type `Shape`: `Shape` does not implement `Display`
enum Shape { Circle(f64), Empty }
fn main() { println(Shape.Circle(1.0)); }
