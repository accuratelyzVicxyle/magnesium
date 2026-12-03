// error: operator `==` cannot be applied to `S` and `S`
struct S { x: i64 }
fn main() {
    let a = (S { x: 1 }, 2);
    if a == a { println(1); }
}
