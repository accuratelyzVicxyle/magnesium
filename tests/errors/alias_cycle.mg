// error: type alias `A` is defined in terms of itself
type A = *B;
type B = [2]A;
fn main() { }
