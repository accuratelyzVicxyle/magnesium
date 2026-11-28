// error: the layout of struct `S` depends on its own size
struct S { a: [sizeof(S)]u8 }
fn main() { var s: S; }
