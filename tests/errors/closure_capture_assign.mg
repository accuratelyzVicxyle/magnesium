// error: `total` is captured by value: the closure has its own read-only copy, which cannot be assigned
fn main() {
    var total = 0;
    let add = |x: i64| total += x;
    add(1);
}
