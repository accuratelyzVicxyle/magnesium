// error: cannot assign: target is immutable
fn f(s: []u8) { s = s[1..]; }
fn main() { f("abc"); }
