// error: `align(...)` needs a compile-time integer
fn main() {
    var n = 8;
    align(n) var x: i64;
}
