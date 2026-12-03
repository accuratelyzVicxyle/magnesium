// error: cannot derive `Hash` for `P`: field `x` (`f64`) does not implement `Hash`
struct P { n: i64, x: f64 }
impl Hash for P {}
fn main() {}
