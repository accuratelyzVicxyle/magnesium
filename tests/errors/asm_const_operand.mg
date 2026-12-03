// error: a `const` operand must be a compile-time integer
fn main() {
    var n: i64 = 1;
    asm x86_64 (k = const n) { "nop" }
}
