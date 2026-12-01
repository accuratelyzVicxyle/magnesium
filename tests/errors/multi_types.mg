// error: undefined name `cout`
// Several type errors in several functions. A `let` that failed hides its variable
// (no follow-up errors where it is used), and an undefined name is reported once per function.
struct Point { x: i64, y: i64 }

fn area(p: Point) i64 {
    let count = p.x * p.y;
    println(cout);
    return cout + 1;
}

fn main() {
    let a: i64 = true;
    println(a + 1);
    a = 2;
    var q = Pont { x: 1 };
    q.z = 3;
    let p = Point { x: 1, y: 2 };
    println(p.lenght);
    prinln("hi");
    p.x = 5;
    if p.x == "five" { println("?"); }
    for i in 0..3 {
        let s: Strng = "x";
        println(s);
    }
}

fn last() bool {
    return 1;
}
