// error: cannot assign: target is immutable
struct P { x: i64 }
fn make() P { return P { x: 1 }; }
fn main() { make().x = 2; }
