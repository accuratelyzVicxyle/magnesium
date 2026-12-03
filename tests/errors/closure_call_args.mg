// error: wrong number of arguments: expected 1, found 2
fn main() {
    let k = 1;
    let f = |x: i64| x + k;
    f(1, 2);
}
