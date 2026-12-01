// error: expected an expression, found `{`
fn f() i64 { return -1; }
fn g() i64 { try f() else { return 1; } return 0; }
fn main() { g(); }
