// error: constant `A` is defined in terms of itself
const A = B + 1;
const B = A + 1;
fn main() { let x = A; }
