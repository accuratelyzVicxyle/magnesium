// error: `try` is not allowed inside `defer` (it would return from there)
fn f() i64 { return -1; }
fn g() i64 { defer { try f(); } return 0; }
fn main() { g(); }
