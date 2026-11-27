// error: cannot assign: target is immutable
struct P { x: i64 }
fn main() { let p = P { x: 1 }; p.x = 2; }
