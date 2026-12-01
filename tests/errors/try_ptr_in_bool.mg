// error: a failed pointer (null) cannot be returned from a function that returns `bool`
fn p() *u8 { return null; }
fn g() bool { let s = try p(); return true; }
fn main() { g(); }
