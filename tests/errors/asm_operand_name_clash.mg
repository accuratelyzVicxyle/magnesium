// error: two operands are called `x`; name one of them with `name = ...`
fn main() {
    var x: i64 = 1;
    asm x86_64 (in(reg) x, out(reg) x) { "nop" }
}
