// error: this pattern has 3 elements, but the value is a tuple of 2: `(i64, bool)`
fn main() {
    let t = (1, true);
    match t {
        (a, b, c) => {}
    }
}
