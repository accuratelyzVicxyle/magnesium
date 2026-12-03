// error: `match` on `Shape` does not handle every variant: missing `Shape.Rect` and `Shape.Empty`
import "std/option";

enum Shape { Circle(f64), Rect { w: f64, h: f64 }, Empty }

fn area(s: Shape) f64 {
    match s {
        Shape.Circle(r) => { return 3.0 * r * r; }
    }
    return 0.0;
}

fn inner(o: Option[Shape]) i64 {
    match o {
        Some(Shape.Circle(_)) => { return 1; }
        Some(Shape.Rect { w, h }) if w > h => { return 2; }
        None => { return 0; }
    }
}

fn flags(o: Option[bool]) i64 {
    match o {
        Some(true) => { return 1; }
        None => { return 0; }
    }
}

fn main() {
    let s = Shape.Empty;
    println(area(s), inner(Option.None), flags(Option.None));
}
