// error: cannot negate a value of type `P`: `P` does not implement `Neg`
struct P { x: i64 }
fn main() {
    let a = P { x: 1 };
    let b = -a;
}
