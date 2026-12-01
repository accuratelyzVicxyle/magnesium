// error: `bool` values can only be compared with `==` and `!=`
fn max[T](a: T, b: T) T {
    if a > b { return a; }
    return b;
}
fn pick[T](a: T) T { return max(a, a); }
fn main() {
    println(max(1, 2));
    let b = pick(true);
}
