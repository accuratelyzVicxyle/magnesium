// error: did you mean `new`?
struct P { x: i64 }
fn P.new() P { return P { x: 1 }; }
fn main() { let p = P.nwe(); }
