// error: this closure captures `g` (64 bytes) and `f` (64 bytes): 128 bytes
fn compose(f: |i64| i64, g: |i64| i64) |i64| i64 { return |x| g(f(x)); }
fn main() {}
