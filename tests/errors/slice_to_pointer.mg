// error: expected `*u8`, found `[]u8` (use `.ptr` to get the pointer of a slice)
fn takes(p: *u8) { }
fn main() { let s: []u8 = "abc"; takes(s); }
