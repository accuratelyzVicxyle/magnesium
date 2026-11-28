// error: a slice has no field `cap` (only `len` and `ptr`)
fn main() { let s: []u8 = "abc"; let c = s.cap; }
