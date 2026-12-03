// error: an asm output must be assignable
fn main() {
    let x: i64 = 1;
    asm x86_64 (out(reg) x) { "mov {x}, 2" }
}
