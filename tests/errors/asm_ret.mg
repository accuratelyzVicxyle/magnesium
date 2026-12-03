// error: `ret` would leave the asm block or change the stack frame; it is not allowed in inline assembly
fn main() {
    asm x86_64 { "ret" }
}
