// error: unknown or unsupported instruction `addd`
// a block for the other architecture is still checked
fn main() {
    asm aarch64 { "addd x0, x0, #1" }
}
