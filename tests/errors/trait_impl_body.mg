// error: expected `{`, found `;`
trait T { fn f(self: *Self); }
struct P { x: i64 }
impl T for P { fn f(self: *P); }
fn main() {}
