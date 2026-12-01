// error: generic function `max` needs type arguments here: `max[...]`
fn max[T](a: T, b: T) T { return a; }
fn main() { let f = max; }
