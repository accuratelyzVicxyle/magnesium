// error: `lock` cannot be used with `mov`
fn main() {
    var p: *i64 = null;
    asm x86_64 (in(reg) p) { "lock mov qword [{p}], 1" }
}
