// error: array type is too large: objects are limited to 2 GiB
var a: [4611686018427387904]i64;
fn main() { a[3] = 9; }
