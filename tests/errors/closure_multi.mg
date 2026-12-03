// error: `n` is captured by value: the closure has its own read-only copy, which cannot be assigned
// Errors inside closure bodies are reported and checking goes on, inside the body and after it.
fn main() {
    var n = 0;
    let a = || n += 1;
    let b = |x| x;
    let c = |x: i64| {
        let y = undefined_name;
        let z: bool = x;
        return y;
    };
    let d = || 1;
    println(d());
    let e: fn() i64 = || n;
    let f = |x: i64| {
        let t = (1, 2);
        return t.5;
    };
    println(a(), b(1), c(2), e(), f(3));
}
