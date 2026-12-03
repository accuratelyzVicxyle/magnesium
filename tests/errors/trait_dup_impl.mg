// error: `P` already implements `Eq`
struct P { x: i64 }
impl Eq for P {}
impl Eq for P {}
fn main() {}
