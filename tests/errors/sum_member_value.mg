// error: a variant of an enum with payloads cannot have a value (`= ...`)
enum Shape { Circle(f64) = 3, Empty }
fn main() { let s = Shape.Empty; }
