// error: `a` is bound twice in this pattern
fn main() { let (a, (b, a)) = (1, (2, 3)); }
