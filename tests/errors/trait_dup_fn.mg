// error: duplicate function `f` in trait `T`
trait T {
    fn f(self: *Self);
    fn f(self: *Self);
}
fn main() {}
