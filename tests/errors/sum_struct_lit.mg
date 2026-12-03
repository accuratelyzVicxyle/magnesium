// error: `Shape` is an enum with payloads, not a struct: construct a variant, `Shape.Variant(...)` or `Shape.Variant { ... }`
enum Shape { Circle(f64), Rect { w: f64, h: f64 } }
fn main() { let s = Shape { w: 1.0 }; }
