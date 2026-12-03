// error: operator `+=` cannot be applied to a tuple of targets
fn main() {
    var a = 1;
    var b = 2;
    (a, b) += (3, 4);
}
