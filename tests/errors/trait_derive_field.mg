// error: cannot derive `Eq` for `P`: field `v` (`V`) does not implement `Eq`
struct V { x: f64 }
struct P { v: V, n: i64 }
impl Eq for P {}
fn main() {}
