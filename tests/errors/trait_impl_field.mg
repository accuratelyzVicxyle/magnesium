// error: struct `P` already has a field named `area`
trait S { fn area(self: *Self) f64; }
struct P { area: f64 }
impl S for P { fn area(self: *P) f64 { return self.area; } }
fn main() {}
