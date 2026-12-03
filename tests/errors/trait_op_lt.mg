// error: operator `<` cannot be applied to `P` and `P`: `P` does not implement `Ord`
struct P { x: i64 }
impl Eq for P {}
fn main() {
    let a = P { x: 1 };
    if a == a && a < a {}
}
