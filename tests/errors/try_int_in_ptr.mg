// error: an error code (a negative `i64`) cannot be returned from a function that returns `*u8`
fn f() i64 { return -1; }
fn g() *u8 { try f(); return "x"; }
fn main() { g(); }
