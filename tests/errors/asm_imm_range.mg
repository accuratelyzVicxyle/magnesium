// error: immediate out of range (a 64-bit operation takes a signed 32-bit immediate)
fn main() {
    var x: i64 = 1;
    asm x86_64 (inout(reg) x) { "add {x}, 0x80000000" }
}
