// error: `bl` would leave the asm block or the function; it is not allowed in inline assembly
fn main() {
    asm aarch64 { "bl main" }
}
