// error: a local function cannot be generic
fn main() {
    fn id[T](x: T) T { return x; }
}
