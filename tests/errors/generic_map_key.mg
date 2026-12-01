// error: operator `==` cannot be applied to `[]u8` and `[]u8`
import "std/map";
fn main() {
    var m: Map[[]u8, i64];
    m.put("x", 1);
}
