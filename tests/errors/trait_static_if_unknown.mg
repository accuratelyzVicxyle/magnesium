// error: unknown trait `Nope`
fn f[T](x: T) { if T: Nope {} }
fn main() { f(1); }
