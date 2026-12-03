// error: `P` is not a struct type
type P = (i64, i64);
fn P.sum(self: P) i64 { return self.0 + self.1; }
fn main() {}
