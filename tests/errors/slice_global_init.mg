// error: initializer is not a compile-time constant of type `[]i64`
fn make() []i64 { var a: [2]i64; return a[..]; }
var g: []i64 = make();
fn main() { }
