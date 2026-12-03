// error: unknown or unsupported instruction `movx`
fn main() {
    var x: i64 = 1;
    asm x86_64 (inout(reg) x) { "movx {x}, 2" }
    println(x);
}
