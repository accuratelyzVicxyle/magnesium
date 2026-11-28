// error: cannot iterate over a value of type `*u8`
fn main() { let p: *u8 = "abc"; for c in p { } }
