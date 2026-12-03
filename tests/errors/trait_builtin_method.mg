// error: `i64` already has a method `less` (from its built-in `Ord`)
trait Cmp { fn less(self: *Self, o: *Self) bool; }
impl Cmp for i64 { fn less(self: *i64, o: *i64) bool { return *self > *o; } }
fn main() {}
