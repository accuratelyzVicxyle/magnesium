// error: variant `Shape.Rect` has named fields: write `Shape.Rect { ... }`
enum Shape { Circle(f64), Rect { w: f64, h: f64 } }
fn main() { let s = Shape.Rect(1.0, 2.0); }
