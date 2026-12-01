// error: struct `Point` is not generic: write `fn Point.norm`
struct Point { x: i64 }
fn Point[T].norm(self: *Point) i64 { return self.x; }
fn main() { }
