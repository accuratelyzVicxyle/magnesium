// error: cannot assign: target is immutable
fn main() { var a: [3]i64; for x in a { x = 2; } }
