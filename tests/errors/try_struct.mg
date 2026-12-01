// error: `try` needs a value that can report a failure
struct P { x: i64 }
fn f() P { return P { x: 1 }; }
fn g() i64 { try f(); return 0; }
fn main() { g(); }
