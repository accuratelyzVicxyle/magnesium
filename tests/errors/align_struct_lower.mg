// error: `align(4)` is less than the natural alignment of `S` (8)
align(4) struct S { a: i64 }
fn main() { println(sizeof(S)); }
