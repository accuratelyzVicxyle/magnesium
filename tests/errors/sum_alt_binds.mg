// error: `x` is not bound by the first pattern of this arm: the patterns of an arm must bind the same names
enum Shape { Circle(f64), Square(f64), Empty }
fn main() {
    let s = Shape.Empty;
    match s { Shape.Circle(r), Shape.Square(x) => {} Shape.Empty => {} }
}
