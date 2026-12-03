// error: `T` has no method `foo`: its bounds (`Ord`) have no function of that name
fn f[T: Ord](x: T) { x.foo(); }
fn main() {}
