// error: index 9 is out of range for an array of length 2
fn main() { var a: [2]i64; let p = &a; p[9] = 1; }
