// error: expected an asm operand
fn main() {
    asm x86_64 (input(reg) 1) { "nop" }
}
