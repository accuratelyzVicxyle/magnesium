// error: a tuple pattern cannot match a value of type `i64`
import "std/option";
fn main() {
    let o = Option.Some(5);
    match o {
        Some((a, b)) => {}
        None => {}
    }
}
