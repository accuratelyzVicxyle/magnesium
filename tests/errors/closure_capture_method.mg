// error: `v` is captured by value: calling `push` (which takes `self: *Vec[i64]`) would change the closure's read-only copy
import "std/vec";
fn main() {
    var v = Vec[i64].new();
    let f = |x: i64| v.push(x);
    f(1);
}
