// error: `Shape` is an enum with payloads: it has no field `w` (reach its payload with `match` or `is`)
enum Shape { Circle(f64), Rect { w: f64, h: f64 } }
fn main() { let s = Shape.Rect { w: 1.0, h: 2.0 }; let w = s.w; }
