// error: cannot print a value of type `P`: `P` does not implement `Display`
struct P { x: i64 }
fn main() { println(P { x: 1 }); }
