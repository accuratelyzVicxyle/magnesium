// error: variant `Shape.Rect` has no field `hh`
enum Shape { Circle(f64), Rect { w: f64, h: f64 } }
fn main() { let s = Shape.Rect { w: 1.0, hh: 2.0 }; }
