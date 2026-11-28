// error: expected `[]i64`, found `*i64` (a pointer has no length; slice it with `p[lo..hi]`)
fn main() { var a: [4]i64; let p: *i64 = &a; let s: []i64 = p; }
