// error: cannot assign: target is immutable
fn main() {
    let a = 1;
    var b = 2;
    (b, a) = (3, 4);
}
