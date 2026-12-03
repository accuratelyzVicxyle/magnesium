// error: `Vec.sort_ord` requires `T: Ord`, but `P` does not implement `Ord`
import "std/vec";
struct P { x: i64 }
fn main() {
    var v: Vec[P];
    v.sort_ord();
}
