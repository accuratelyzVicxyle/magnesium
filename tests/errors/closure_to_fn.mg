// error: this closure captures `k`, so it cannot be a plain `fn(i64) i64`
fn main() {
    let k = 1;
    let f: fn(i64) i64 = |x| x + k;
}
