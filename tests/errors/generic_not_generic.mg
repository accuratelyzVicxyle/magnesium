// error: type `Point` is not generic: it takes no type arguments
struct Point { x: i64 }
fn main() { var p: Point[i64]; }
