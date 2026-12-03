// error: `P.f` cannot be the function `f` of trait `T`: expected `fn(*P) i64`, found `fn(P) i64`
trait T { fn f(self: *Self) i64; }
struct P { x: i64 }
fn P.f(self: P) i64 { return self.x; }
impl T for P {}
fn main() {}
