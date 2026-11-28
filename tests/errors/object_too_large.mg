// error: array type is too large: objects are limited to 2 GiB
struct S { a: [2147483648]u8, c: i64 }
var s: S;
fn main() { s.c = 77; }
