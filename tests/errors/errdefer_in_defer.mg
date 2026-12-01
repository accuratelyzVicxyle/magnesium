// error: `errdefer` is not allowed inside another `defer`
fn g() i64 { defer { errdefer println("x"); } return 0; }
fn main() { g(); }
