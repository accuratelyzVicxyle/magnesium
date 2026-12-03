// error: `f64` needs a float register (`freg`), not `reg`
fn main() {
    let f = 1.5;
    asm x86_64 (in(reg) f) { "nop" }
}
