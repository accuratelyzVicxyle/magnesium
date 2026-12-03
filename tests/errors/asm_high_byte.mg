// error: the high byte registers (ah, bh, ch, dh) are not supported
fn main() {
    asm x86_64 { "mov ah, 1" }
}
