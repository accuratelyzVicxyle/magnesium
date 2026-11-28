// error: the `len` and `ptr` of a slice are read-only; assign a new slice instead
fn main() { var a: [4]i64; var s = a[..]; s.len = 2; }
