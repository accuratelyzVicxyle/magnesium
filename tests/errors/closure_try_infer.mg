// error: `try` needs the closure's result type
fn parse(x: i64) i64 { return x; }
fn main() {
    let f = |x: i64| {
        let v = try parse(x);
        return v;
    };
}
