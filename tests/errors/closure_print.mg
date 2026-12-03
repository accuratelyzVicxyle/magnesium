// error: cannot print a value of type `|i64| i64`
fn main() {
    let k = 1;
    let f = |x: i64| x + k;
    println(f);
}
