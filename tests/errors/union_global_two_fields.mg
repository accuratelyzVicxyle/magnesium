// error: a union literal sets at most one field
union U { a: i64, b: f64 }
var u: U = U { a: 1, b: 2.0 };
fn main() {}
