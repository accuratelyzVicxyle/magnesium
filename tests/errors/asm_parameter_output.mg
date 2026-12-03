// error: an asm output must be assignable
fn f(x: i64) {
    asm aarch64 (inout(reg) x) { "add {x}, {x}, #1" }
}
fn main() { f(1); }
