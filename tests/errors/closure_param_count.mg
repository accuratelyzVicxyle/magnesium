// error: this closure takes 2 parameters, but `|i64| i64` takes 1
fn main() { let f: |i64| i64 = |a, b| a; }
