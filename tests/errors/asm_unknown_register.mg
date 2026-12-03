// error: unknown register `rxx` for x86_64
fn main() {
    asm x86_64 (in(rxx) 1) { "nop" }
}
