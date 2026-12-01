// error: generic instantiation is nested more than 64 levels deep
fn grow[T](x: T) { grow(&x); }
fn main() { grow(1); }
