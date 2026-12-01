// error: `max` takes 1 type argument, found 2
fn max[T](a: T, b: T) T { return a; }
fn main() { let m = max[i64, i64](1, 2); }
