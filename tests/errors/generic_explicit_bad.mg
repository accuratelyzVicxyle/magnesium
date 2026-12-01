// error: type argument 1 of `max` is not a type
fn max[T](a: T, b: T) T { return a; }
fn main() { let m = max[1](1, 2); }
