// error: say what to return on failure: `try ... else VALUE`
fn ok() bool { return false; }
fn g() i64 { try ok(); return 0; }
fn main() { g(); }
