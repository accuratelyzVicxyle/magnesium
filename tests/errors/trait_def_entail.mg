// error: `max` requires `T: Ord`, but the type parameter `T` is not known to implement `Ord` (add it to its bounds)
fn max[T: Ord](a: T, b: T) T { if a < b { return b; } return a; }
fn f[T: Eq](a: T) T { return max(a, a); }
fn main() {}
