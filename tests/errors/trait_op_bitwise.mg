// error: operator `&` cannot be applied to `P`
struct P { x: i64 }
fn main() {
    let a = P { x: 1 };
    let b = a & a;
}
