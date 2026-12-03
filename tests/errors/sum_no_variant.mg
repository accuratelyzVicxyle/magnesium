// error: enum `Shape` has no variant `Circel`
enum Shape { Circle(f64), Empty }
fn main() {
    let s = Shape.Empty;
    match s { Shape.Circel(r) => {} _ => {} }
}
