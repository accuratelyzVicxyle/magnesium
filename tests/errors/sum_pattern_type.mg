// error: this pattern is of type `Shape`, but the matched value has type `Option[i64]`
import "std/option";
enum Shape { Circle(f64), Empty }
fn main() {
    let o = Option.Some(1);
    match o { Shape.Circle(r) => {} _ => {} }
}
