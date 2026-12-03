// error: an `impl` is for a named type: a struct, an enum with payloads, a generic type or a built-in type such as `i64`
struct P { x: i64 }
impl Eq for *P {}
fn main() {}
