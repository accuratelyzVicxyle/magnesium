// error: `try` is only allowed inside a function
fn f() i64 { return -1; }
var g: i64 = try f();
fn main() { }
