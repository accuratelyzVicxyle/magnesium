// error: a failed `bool` (false) cannot be returned from a function that returns `i64`
fn ok() bool { return false; }
fn g() i64 { try ok(); return 0; }
fn main() { g(); }
