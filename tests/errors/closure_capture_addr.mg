// error: `k` is captured by value: the closure has its own read-only copy, which cannot be pointed to
fn main() {
    let k = 1;
    let f = || &k;
}
