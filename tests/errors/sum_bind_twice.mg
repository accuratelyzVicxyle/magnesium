// error: `a` is bound twice in this pattern
enum P { Two(i64, i64), Empty }
fn main() { let p = P.Empty; match p { P.Two(a, a) => {} _ => {} } }
