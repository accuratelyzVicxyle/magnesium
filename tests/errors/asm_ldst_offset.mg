// error: offset out of range
fn main() {
    asm aarch64 { "ldr x0, [x1, #3]" "ldr x0, [x1, #40000]" }
}
