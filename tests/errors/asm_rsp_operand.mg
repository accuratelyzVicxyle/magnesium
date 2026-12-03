// error: `rsp` cannot be an operand: `rsp` is the stack pointer
fn main() {
    asm x86_64 (in(rsp) 1) { "nop" }
}
