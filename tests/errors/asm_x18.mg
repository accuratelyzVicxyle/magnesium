// error: `x18` cannot be clobbered: x18 is the platform register (reserved on macOS)
fn main() {
    asm aarch64 (clobber(x18)) { "nop" }
}
