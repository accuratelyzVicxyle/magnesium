// error: `is` can bind names only in the condition of an `if` or `while` (also joined by `&&`); write `_` here
enum Shape { Circle(f64), Empty }
fn main() { let s = Shape.Empty; if s is Shape.Circle(r) || true { println(r); } }
