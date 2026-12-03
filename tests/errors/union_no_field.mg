// error: union `U` has no field `c`
union U { a: i64, b: f64 }
fn main() { var u = U { a: 1 }; println(u.c); }
