// error: `align(2)` would lower the alignment of field `b` below its natural 8
struct S { a: u8, align(2) b: i64 }
fn main() { println(sizeof(S)); }
