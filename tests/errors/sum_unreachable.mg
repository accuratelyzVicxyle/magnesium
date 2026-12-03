// error: this pattern is unreachable: `Shape.Circle` is already matched by an earlier arm
enum Shape { Circle(f64), Empty }
fn f(s: Shape) {
    match s {
        Shape.Circle(_) => {}
        Shape.Circle(r) => {}
        Shape.Empty => {}
    }
}
fn main() { f(Shape.Empty); }
