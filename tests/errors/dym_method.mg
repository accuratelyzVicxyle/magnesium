// error: did you mean `norm`?
struct V { x: i64 }
fn V.norm(self: *V) i64 { return self.x; }
fn main() { var v = V { x: 1 }; println(v.nrom()); }
