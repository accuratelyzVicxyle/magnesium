// Tuple patterns in `match` and `is`: nested, mixed with variants and constants, guards,
// bindings by pointer, exhaustiveness.
import "std/option";

enum Shape { Circle(f64), Rect { w: f64, h: f64 }, Empty }

fn classify(x: i64, o: Option[i64]) *u8 {
    match (x, o) {
        (0, None) => { return "zero and none"; }
        (_, Some(v)) if v > 0 => { return "some positive"; }
        (n, Some(_)) => {
            if n > 0 { return "some, x positive"; }
            return "some, x not positive";
        }
        (_, None) => { return "none"; }
    }
}

fn both(a: bool, b: bool) i64 {
    match (a, b) { // all four combinations: exhaustive without `_`
        (true, true) => { return 3; }
        (true, false) => { return 2; }
        (false, true) => { return 1; }
        (false, false) => { return 0; }
    }
}

fn area(p: (Shape, i64)) f64 {
    match p {
        (Shape.Circle(r), n) => { return 3.0 * r * r * (n as f64); }
        (Shape.Rect { w, h }, n) if n > 1 => { return w * h * (n as f64); }
        (Shape.Rect { w, h: height }, _) => { return w * height; }
        (Shape.Empty, _) => { return 0.0; }
    }
}

fn zeros(t: (i64, i64, i64)) i64 {
    match t {
        (0, 0, 0) => { return 3; }
        (0, 0, _), (0, _, 0), (_, 0, 0) => { return 2; }
        (0, _, _), (_, 0, _), (_, _, 0) => { return 1; }
        _ => { return 0; }
    }
}

fn main() {
    println(classify(0, Option.None), "; ", classify(5, Option.Some(3)), "; ", classify(5, Option.Some(-3)), "; ",
            classify(-5, Option.Some(-3)), "; ", classify(7, Option.None));
    println(both(true, false), both(false, false), both(true, true), both(false, true));
    println(area((Shape.Circle(1.0), 2)), " ", area((Shape.Rect { w: 2.0, h: 3.0 }, 2)), " ",
            area((Shape.Rect { w: 2.0, h: 3.0 }, 1)), " ", area((Shape.Empty, 9)));
    println(zeros((0, 0, 0)), zeros((0, 5, 0)), zeros((4, 0, 6)), zeros((1, 2, 3)));

    // through a pointer: the bindings point into the tuple
    var q = (1, (2, 3));
    match &q {
        (a, (b, c)) => {
            *a = 10;
            *c = *b * 15;
        }
    }
    println(q.0, " ", q.1.0, " ", q.1.1);

    // `is`
    let pr = (Option.Some(1), Option.Some(2));
    if pr is (Some(a), Some(b)) && a < b { println("both: ", a + b); }
    if !(pr is (None, _)) { println("first is some"); }
    let nested = ((1, true), Option.Some((2, 3)));
    if nested is ((x, true), Some((y, z))) { println(x + y + z); }
    var it = (0, 5);
    while it is (i, n) && i < n {
        it = (i + 1, n);
    }
    println(it.0);
}
