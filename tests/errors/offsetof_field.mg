// error: struct `S` has no field `q`
struct S { a: u8, b: i64 }
fn main() { println(offsetof(S, q)); }
