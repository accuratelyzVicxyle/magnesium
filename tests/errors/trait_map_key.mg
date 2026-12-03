// error: `Point` does not implement `Hash`
import "std/map";
struct Point { x: i64 }
impl Eq for Point {}
fn main() {
    var m: Map[Point, i64];
    m.put(Point { x: 1 }, 2);
}
