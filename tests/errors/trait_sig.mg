// error: `P.f` does not match the function `f` of trait `T`: expected `fn(*P, i64) i64`, found `fn(*P, i32) i64`
trait T { fn f(self: *Self, n: i64) i64; }
struct P { x: i64 }
impl T for P { fn f(self: *P, n: i32) i64 { return 0; } }
fn main() {}
