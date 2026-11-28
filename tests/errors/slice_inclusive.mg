// error: a slice excludes its end: write `lo..hi`, not `lo..=hi`
fn main() { var a: [4]i64; let s = a[1..=2]; }
