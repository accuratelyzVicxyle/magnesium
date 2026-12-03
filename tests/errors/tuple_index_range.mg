// error: tuple `(i64, i64)` has 2 elements: `.2` is out of range (`.0` to `.1`)
fn main() {
    let t = (1, 2);
    println(t.2);
}
