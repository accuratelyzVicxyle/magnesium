// error: a pointer has no length: give the slice an end, `p[lo..hi]`
fn main() { let p: *u8 = "abc"; let s = p[1..]; }
