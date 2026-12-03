// error: operator `+` cannot be applied to `T`: the type parameter `T` is not known to implement `Add` (add it to its bounds)
// (never called: a generic with bounds is checked where it is declared)
fn sum2[T: Ord](a: T, b: T) T { return a + b; }
fn main() {}
