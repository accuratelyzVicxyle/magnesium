// error: `Option[P]` does not implement `Eq`
import "std/option";
struct P { x: i64 }
fn main() {
    let a = Option.Some(P { x: 1 });
    println(a == a);
}
