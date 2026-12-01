// error: type mismatch in `try ... else` value: expected `i64`, found `*u8`
fn f() i64 { return -1; }
fn g() i64 { try f() else "failed"; return 0; }
fn main() { g(); }
