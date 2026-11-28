// error: a struct literal in a condition or loop header needs parentheses
struct P { x: i64 }
fn main() { if P { x: 1 }.x == 1 { } }
