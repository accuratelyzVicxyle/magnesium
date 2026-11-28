// error: type mismatch in argument: expected `[]i32`, found `*[4]i64`
fn takes(s: []i32) { }
fn main() { var a: [4]i64; takes(&a); }
