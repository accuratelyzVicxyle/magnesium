// error: mismatched types for `==`: `(i64, i64)` and `(i64, f64)`
fn main() {
    let a = (1, 2);
    let b = (1, 2.5);
    if a == b {}
}
