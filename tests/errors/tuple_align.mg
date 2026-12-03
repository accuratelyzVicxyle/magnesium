// error: `align(N)` applies to one variable, not to the names of a tuple pattern
fn main() {
    align(16) var (a, b) = (1, 2);
}
