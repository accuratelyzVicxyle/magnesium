// error: a closure can only be compared with `null`
fn main() {
    let k = 1;
    let f = |x: i64| x + k;
    let g = f;
    if f == g {}
}
