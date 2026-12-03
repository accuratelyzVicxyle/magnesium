// error: `max` requires `T: Ord`, but `Point` does not implement `Ord`
struct Point { x: i64, y: i64 }
fn Point.less(self: *Point, other: *Point) bool { return self.x < other.x; }
struct Holder[T: Eq + Display] { item: T }
fn max[T: Ord](a: T, b: T) T { if a < b { return b; } return a; }
fn show[T: Display](x: T) { println(x); }
fn main() {
    let p = Point { x: 1, y: 2 };
    let m = max(p, p);
    show(p);
    var h: Holder[Point];
    show(3);
    let f = show[[]i64];
}
