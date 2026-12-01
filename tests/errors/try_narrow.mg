// error: an error code of type `i64` might not fit in the function's result type `i32`
fn f() i64 { return -1; }
fn g() i32 { try f(); return 0; }
fn main() { g(); }
