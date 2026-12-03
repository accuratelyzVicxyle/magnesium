// error: `g` is not a function of trait `T`
trait T { fn f(self: *Self); }
struct P { x: i64 }
impl T for P {
    fn f(self: *P) {}
    fn g(self: *P) {}
}
fn main() {}
