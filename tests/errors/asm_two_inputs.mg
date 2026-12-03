// error: two inputs are in `rdi`
fn main() {
    asm x86_64 (in(rdi) 1, in(rdi) 2) { "nop" }
}
