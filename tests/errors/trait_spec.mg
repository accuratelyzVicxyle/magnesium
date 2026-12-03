// error: a format spec cannot be applied to `P` (its `Display` writes it): write `{}`
struct P { x: i64 }
impl Display for P {}
fn main() { printfln("{:>5}", P { x: 1 }); }
