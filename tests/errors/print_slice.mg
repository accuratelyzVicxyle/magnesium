// error: cannot print a value of type `[]i64` (only `[]u8` prints as text; print the elements in a loop)
fn main() { var a: [4]i64; println(a[..]); }
