// error: `try` needs a value that can report a failure: a signed integer (negative), a `bool` (false) or a pointer (null), not `u64`
fn f() u64 { return 1; }
fn g() i64 { try f(); return 0; }
fn main() { g(); }
