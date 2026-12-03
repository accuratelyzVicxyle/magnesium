// error: `priv` is not allowed before `impl`
struct P { x: i64 }
priv impl Eq for P {}
fn main() {}
