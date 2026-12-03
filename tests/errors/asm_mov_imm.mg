// error: cannot be moved in one instruction; use movz and movk
fn main() {
    asm aarch64 { "mov x0, #0x123456789" }
}
