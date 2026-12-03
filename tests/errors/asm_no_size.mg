// error: operation size not specified
fn main() {
    var p: *i64 = null;
    asm x86_64 (in(reg) p) { "inc [{p}]" }
}
