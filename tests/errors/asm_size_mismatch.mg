// error: operand sizes do not match (8 and 4 bytes)
fn main() {
    asm x86_64 { "add rax, ecx" }
}
