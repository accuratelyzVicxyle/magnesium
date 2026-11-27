// error: cannot print a value of type `P`
struct P { x: i64 }
fn main() { let p = P { x: 1 }; println(p); }
