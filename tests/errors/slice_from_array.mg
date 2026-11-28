// error: expected `[]i64`, found `[4]i64` (take a slice of the array with `a[..]` or `&a`)
fn main() { var a: [4]i64; let s: []i64 = a; }
