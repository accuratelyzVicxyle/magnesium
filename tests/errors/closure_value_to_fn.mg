// error: expected `fn(i64) i64`, found `|i64| i64` (a closure does not convert to a plain `fn`: it may carry captured values)
fn apply(f: fn(i64) i64) i64 { return f(1); }
fn main() {
    let k = 1;
    let c = |x: i64| x + k;
    apply(c);
}
