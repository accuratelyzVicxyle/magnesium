// error: unknown operand `y` in the asm text
fn main() {
    var x: i64 = 1;
    asm x86_64 (inout(reg) x) { "add {x}, {y}" }
}
