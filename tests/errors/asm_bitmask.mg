// error: 0x12345 is not a logical immediate
fn main() {
    asm aarch64 { "and x0, x1, #0x12345" }
}
