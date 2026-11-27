// error: struct `P` has no field `y`
struct P { x: i64 }
fn main() { var p = P { x: 1 }; p.y = 2; }
