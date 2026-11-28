// error: function `Pair.sum` is already defined
struct Pair { x: i64, y: i64 }
type Vec2 = Pair;
fn Pair.sum(self: *Pair) i64 { return self.x + self.y; }
fn Vec2.sum(self: *Vec2) i64 { return 0; }
fn main() { }
