// error: expected a label of this asm block (jumps cannot leave it)
fn main() {
    asm aarch64 { "b nowhere" }
}
