// error: unknown architecture `arm64` after `asm` (expected `x86_64` or `aarch64`)
fn main() {
    asm arm64 { "nop" }
}
