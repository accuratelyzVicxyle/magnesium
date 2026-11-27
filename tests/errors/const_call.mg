// error: `const` initializer must be a compile-time constant expression
fn f() i64 { return 1; }
const X = f();
fn main() { }
