// error: `try` in a function that returns nothing would drop the failure
fn f() i64 { return -1; }
fn main() { try f(); }
