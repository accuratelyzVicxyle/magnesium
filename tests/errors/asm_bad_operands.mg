// error: invalid operands for `lea`
fn main() {
    var x: i64 = 1;
    asm x86_64 (inout(reg) x) { "lea {x}, 5" }
}
