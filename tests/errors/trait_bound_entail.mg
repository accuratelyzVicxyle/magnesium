// error: `max` requires `T: Ord`, but `Pt` does not implement `Ord`
// (biggest has no bounds: it is checked per instance, and the instance for Pt fails)
struct Pt { x: i64 }
impl Eq for Pt {}
fn max[T: Ord](a: T, b: T) T { if a < b { return b; } return a; }
fn biggest[T](a: T, b: T) T { return max(a, b); }
fn main() { biggest(Pt { x: 1 }, Pt { x: 2 }); }
