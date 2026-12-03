// error: this closure can reach its end without returning a value
fn main() {
    let f: |i64| i64 = |x| {
        if x > 0 { return 1; }
    };
}
