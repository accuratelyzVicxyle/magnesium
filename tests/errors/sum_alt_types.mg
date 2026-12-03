// error: `r` has type `i64` here but `f64` in the first pattern of this arm
enum Shape { Circle(f64), Count(i64), Empty }
fn main() {
    let s = Shape.Empty;
    match s { Shape.Circle(r), Shape.Count(r) => {} Shape.Empty => {} }
}
