// error: mismatched types for `+`: `u32` and `i64`
type Id = u32;
fn main() { let a: Id = 1; let b: i64 = 2; let c = a + b; }
